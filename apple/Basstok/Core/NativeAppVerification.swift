import CryptoKit
import DeviceCheck
import Foundation


struct NativeAppChallenge: Decodable, Sendable {
    let challenge: String
    let expires_at: UInt64
    let android_project_number: UInt64

    func appleHash(now: Date = Date()) throws -> Data {
        guard challenge.utf8.count == 64,
              challenge.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              android_project_number == 0,
              Double(expires_at) > now.timeIntervalSince1970,
              Double(expires_at) <= now.timeIntervalSince1970 + 330
        else { throw BasstokTransportError.invalidResponse }
        return Data(SHA256.hash(data: Data(challenge.utf8)))
    }
}

struct AppleAppProof: Sendable {
    let keyID: String
    let attestation: Data
}


struct PhoneDeviceChallenge: Decodable, Sendable {
    let challenge: String
    let expires_at: UInt64
    let registered: Bool

    func clientDataHash(now: Date = Date()) throws -> Data {
        try NativeAppChallenge(challenge: challenge, expires_at: expires_at,
            android_project_number: 0).appleHash(now: now)
    }

    static func requestHash(origin: URL, path: String, number: String, channel: String, binding: String,
                            voiceCallerIDConsent: Bool = false) throws -> String {
        guard origin.scheme == "https", let host = origin.host,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.isEmpty || origin.path == "/",
              path.hasPrefix("/api/v1/"), ![path, number, channel, binding].contains(where: { $0.contains("\n") })
        else { throw BasstokTransportError.invalidResponse }
        let port = origin.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        let material = ["basstok-sms-v2", "https://" + host.lowercased() + port, path, number, channel, binding,
            "voice_caller_id_consent=" + (voiceCallerIDConsent ? "true" : "false")].joined(separator: "\n")
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct PhoneDeviceProof: Encodable, Sendable {
    let key_id: String
    let challenge: String
    let token: String
    let assertion: Bool
}

protocol PhoneDeviceAttesting: Sendable {
    func keyID() async throws -> String
    func proof(keyID: String, challenge: PhoneDeviceChallenge) async throws -> PhoneDeviceProof
}

actor ApplePhoneDevice: PhoneDeviceAttesting {
    static let shared = ApplePhoneDevice()
    private let storageKey = "basstok.phone-app-attest-key.production"
    private var generation: Task<String, Error>?

    func keyID() async throws -> String {
        guard DCAppAttestService.shared.isSupported else {
            throw BasstokTransportError.phoneDeviceVerificationUnavailable
        }
        if let existing = UserDefaults.standard.string(forKey: storageKey),
           Data(base64Encoded: existing)?.count == 32 { return existing }
        if let generation { return try await generation.value }
        let operation = Task { try await DCAppAttestService.shared.generateKey() }
        generation = operation
        defer { generation = nil }
        let key = try await operation.value
        guard Data(base64Encoded: key)?.count == 32 else { throw BasstokTransportError.invalidResponse }
        UserDefaults.standard.set(key, forKey: storageKey)
        return key
    }

    func proof(keyID: String, challenge: PhoneDeviceChallenge) async throws -> PhoneDeviceProof {
        guard keyID == UserDefaults.standard.string(forKey: storageKey) else { throw CancellationError() }
        let hash = try challenge.clientDataHash()
        do {
            let bytes: Data
            if challenge.registered {
                bytes = try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: hash)
            } else {
                bytes = try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: hash)
            }
            guard !bytes.isEmpty, bytes.count <= 32_768 else { throw BasstokTransportError.invalidResponse }
            return PhoneDeviceProof(key_id: keyID, challenge: challenge.challenge,
                token: bytes.base64EncodedString(), assertion: challenge.registered)
        } catch {
            if let failure = error as? DCError, failure.code == .invalidKey,
               UserDefaults.standard.string(forKey: storageKey) == keyID {
                UserDefaults.standard.removeObject(forKey: storageKey)
            }
            throw error
        }
    }
}

