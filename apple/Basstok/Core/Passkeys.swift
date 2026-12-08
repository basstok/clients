import AuthenticationServices
import Foundation
import UIKit

@MainActor
protocol ProviderBrowsing {
    func open(provider: URL, destination: URL, completion: @escaping @MainActor (URL?, Bool) -> Void) throws
    func cancel()
}

@MainActor
final class ProviderBrowser: NSObject, ProviderBrowsing, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var anchor: ASPresentationAnchor?
    private var requestID = UUID()

    func open(provider: URL, destination: URL,
              completion: @escaping @MainActor (URL?, Bool) -> Void) throws {
        cancel()
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow),
              let host = destination.host else { throw BasstokTransportError.invalidResponse }
        anchor = window
        let identity = UUID()
        requestID = identity
        let session = ASWebAuthenticationSession(url: provider,
            callback: .https(host: host, path: destination.path)) { [weak self] url, error in
                let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                let callback = error == nil ? url : nil
                Task { @MainActor in
                    guard let self, self.requestID == identity else { return }
                    self.session = nil
                    self.anchor = nil
                    completion(callback, cancelled)
                }
            }
        session.presentationContextProvider = self
        self.session = session
        guard session.start() else {
            cancel()
            throw BasstokTransportError.invalidResponse
        }
    }

    func cancel() {
        requestID = UUID()
        session?.cancel()
        session = nil
        anchor = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor! }
}


@MainActor
protocol PasskeyAuthorizing {
    func authorize(options: PasskeyOptions, registration: Bool, origin: URL) async throws -> PasskeyResponse
    func cancel()
}

extension PasskeyAuthorizing {
    func cancel() {}
}

enum PasskeyEncoding {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) throws -> Data {
        guard !text.isEmpty, text.utf8.count <= 4096,
              text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw BasstokTransportError.invalidResponse
        }
        let padded = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), encode(data) == text else {
            throw BasstokTransportError.invalidResponse
        }
        return data
    }

    static func validateTrust(rpID: String, origin: URL) throws {
        guard origin.scheme == "https", origin.user == nil, origin.password == nil,
              origin.port == nil || origin.port == 443,
              let host = origin.host, rpID == "basstok.com",
              host == rpID || host.hasSuffix(".basstok.com") else {
            throw BasstokTransportError.passkeyAssociationUnavailable
        }
    }

    static func credentialName(options: PasskeyOptions, origin: URL) throws -> String {
        try validateTrust(rpID: options.rp_id, origin: origin)
        let identity = options.handle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = identity?.isEmpty == false ? identity : options.display_name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty, let hostname = origin.host else {
            throw BasstokTransportError.invalidResponse
        }
        return "\(name) · \(hostname)"
    }
}

struct RecoveryEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let origin: URL
    let token: String
}

struct PendingEmailSignIn: Sendable {
    let origin: URL
    let email: String
    let completion: String
    let expires: Date

    func accepts(_ entry: RecoveryEntry, currentOrigin: URL?, now: Date = Date()) -> Bool {
        expires > now && origin == entry.origin && currentOrigin == origin
    }
}

func passkeyErrorMessage(_ error: any Error) -> String {
    if let error = error as? BasstokAPIError { return error.localizedDescription }
    if let error = error as? BasstokTransportError { return error.localizedDescription }
    if error is URLError { return localized("Couldn’t reach this community. Try again.") }
    return localized("Couldn’t create your passkey. Try again.")
}

enum RecoveryLink {
    static func parse(_ text: String, parameter: String = "recovery_token", expectedOrigin: URL? = nil) throws -> RecoveryEntry {
        guard text.utf8.count <= 2048, let url = URLComponents(string: text), url.scheme == "https",
              let host = url.host,
              expectedOrigin != nil || ((host == "basstok.com" || host.hasSuffix(".basstok.com")) && url.port == nil),
              url.user == nil, url.password == nil, url.fragment == nil,
              url.percentEncodedPath == "/account", let query = url.queryItems,
              query.count == 1, query[0].name == parameter, let token = query[0].value,
              token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              url.percentEncodedQuery == parameter + "=" + token,
              let origin = URL(string: "https://" + host + (url.port.map { ":" + String($0) } ?? "")),
              origin.host == host, expectedOrigin == nil || origin == expectedOrigin,
              text == origin.absoluteString + "/account?" + parameter + "=" + token else {
            throw BasstokTransportError.invalidRecoveryLink
        }
        return RecoveryEntry(origin: origin, token: token)
    }

    static func token(_ text: String, origin: URL) throws -> String {
        let entry = try parse(text)
        guard entry.origin == origin else { throw BasstokTransportError.invalidRecoveryLink }
        return entry.token
    }
}

@MainActor
final class PlatformPasskeys: NSObject, PasskeyAuthorizing,
    ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<PasskeyResponse, any Error>?
    private var controller: ASAuthorizationController?
    private var anchor: UIWindow?
    private var requestID: UUID?

    func cancel() {
        controller?.cancel()
        finish(.failure(CancellationError()))
    }

    func authorize(options: PasskeyOptions, registration: Bool, origin: URL) async throws -> PasskeyResponse {
        guard continuation == nil else { throw BasstokTransportError.invalidResponse }
        try PasskeyEncoding.validateTrust(rpID: options.rp_id, origin: origin)
        let challenge = try PasskeyEncoding.decode(options.challenge)
        guard challenge.count == 32 else { throw BasstokTransportError.invalidResponse }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.rp_id)
        let request: ASAuthorizationRequest
        if registration {
            guard let handle = options.user_handle else {
                throw BasstokTransportError.invalidResponse
            }
            let name = try PasskeyEncoding.credentialName(options: options, origin: origin)
            let userID = try PasskeyEncoding.decode(handle)
            guard userID.count == 32 else { throw BasstokTransportError.invalidResponse }
            let registrationRequest = provider.createCredentialRegistrationRequest(
                challenge: challenge, name: name, userID: userID)
            registrationRequest.userVerificationPreference = .required
            registrationRequest.attestationPreference = .none
            request = registrationRequest
        } else {
            let assertionRequest = provider.createCredentialAssertionRequest(challenge: challenge)
            assertionRequest.userVerificationPreference = .required
            request = assertionRequest
        }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow)
        else { throw BasstokTransportError.invalidResponse }
        anchor = window
        let requestID = UUID()
        self.requestID = requestID
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let controller = ASAuthorizationController(authorizationRequests: [request])
                self.controller = controller
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor in
                guard self.requestID == requestID else { return }
                self.controller?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor!
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard controller === self.controller else { return }
        if let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
           let attestation = credential.rawAttestationObject {
            finish(.success(PasskeyResponse(credential_id: PasskeyEncoding.encode(credential.credentialID),
                client_data_json: PasskeyEncoding.encode(credential.rawClientDataJSON),
                attestation_object: PasskeyEncoding.encode(attestation))))
        } else if let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
            finish(.success(PasskeyResponse(credential_id: PasskeyEncoding.encode(credential.credentialID),
                client_data_json: PasskeyEncoding.encode(credential.rawClientDataJSON),
                authenticator_data: PasskeyEncoding.encode(credential.rawAuthenticatorData),
                signature: PasskeyEncoding.encode(credential.signature),
                user_handle: PasskeyEncoding.encode(credential.userID))))
        } else { finish(.failure(BasstokTransportError.invalidResponse)) }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        guard controller === self.controller else { return }
        if (error as? ASAuthorizationError)?.code == .canceled { finish(.failure(CancellationError())) }
        else { finish(.failure(error)) }
    }

    private func finish(_ result: Result<PasskeyResponse, any Error>) {
        let pending = continuation
        continuation = nil
        requestID = nil
        controller = nil
        anchor = nil
        pending?.resume(with: result)
    }
}
