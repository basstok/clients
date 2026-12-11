import CryptoKit
import Darwin
import DeviceCheck
import Foundation

struct PhoneCallHistoryPage: Decodable, Sendable {
    let items: [RecentPhoneCall]
    let nextBefore: UInt64?

    enum CodingKeys: String, CodingKey {
        case items
        case nextBefore = "next_before"
    }
}


struct BasstokAPIError: Error, Equatable, LocalizedError, Sendable {
    let status: Int
    let code: String
    let message: String
    let retryable: Bool
    let retryAfter: TimeInterval?

    var errorDescription: String? { localized(message) }
    var isSessionExpired: Bool {
        status == 401 && (code == "invalid_session" || code == "authentication_required")
    }
    var isDefinitivePresentationClosure: Bool {
        (status == 403 && code != "member_admission_required") || status == 404
    }
    var isAccountAddressUnavailable: Bool {
        status == 421 && code == "account_mismatch"
    }
    var phoneCodeRequestMessage: String {
        guard status == 429, code == "phone_verification_limited" else {
            return localized("Couldn’t continue. Try again later.")
        }
        guard let retryAfter, retryAfter.isFinite, retryAfter > 0, retryAfter <= 86400 else {
            return localized("Too many attempts. Try again later.")
        }
        let minutes = Int((retryAfter / 60).rounded(.up))
        return minutes == 1 ? localized("Try again in 1 minute.") :
            localized("Try again in {0} minutes.", String(minutes))
    }
}

enum BasstokTransportError: Error, LocalizedError, Sendable {
    case invalidCommunityAddress
    case passkeyAssociationUnavailable
    case invalidRecoveryLink
    case invalidResponse
    case invalidMemberSearchQuery
    case payloadTooLarge
    case mediaPermissionDenied
    case mediaCaptureFailed
    case memberConnectionRequired
    case phoneDeviceVerificationUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidCommunityAddress:
            localized("Enter a valid Basstok address.")
        case .passkeyAssociationUnavailable:
            localized("Device access isn’t available for this account in the app yet.")
        case .invalidRecoveryLink:
            localized("Use the recovery link sent for this community.")
        case .invalidResponse:
            localized("The community returned a response Basstok couldn’t understand.")
        case .invalidMemberSearchQuery:
            localized("Use a shorter name to search this community.")
        case .payloadTooLarge:
            localized("This attachment is too large to send.")
        case .mediaPermissionDenied:
            localized("Allow microphone or camera access in Settings to record media.")
        case .mediaCaptureFailed:
            localized("The recording couldn’t be completed.")
        case .memberConnectionRequired:
            localized("Connect with every participant before starting a call.")
        case .phoneDeviceVerificationUnavailable:
            localized("Couldn’t verify this iPhone. Try again.")
        }
    }
}

enum APIAuthorizationContextError: Error, Equatable, Sendable {
    case staleOrMissingContext
}

struct APIAuthorizationContext: Equatable, Sendable {
    let generation: UInt64
    let id: UUID
}

private enum APIAuthorizationTaskContext {
    @TaskLocal static var id: UUID?
}

let maximumMemberSearchQueryBytes = 256

func isMemberSearchASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x09 ... 0x0D, 0x20:
        return true
    default:
        return false
    }
}

func trimmedMemberSearchQuery(_ input: String) -> Substring {
    let scalars = input.unicodeScalars
    var lowerBound = scalars.startIndex
    while lowerBound != scalars.endIndex,
          isMemberSearchASCIIWhitespace(scalars[lowerBound])
    {
        scalars.formIndex(after: &lowerBound)
    }

    var upperBound = scalars.endIndex
    while upperBound != lowerBound {
        let candidate = scalars.index(before: upperBound)
        guard isMemberSearchASCIIWhitespace(scalars[candidate]) else { break }
        upperBound = candidate
    }
    return input[lowerBound ..< upperBound]
}

struct AssetFileExpectation: Equatable, Sendable {
    let size: UInt64
    let sha256: String
}

struct ValidatedAssetUploadProgress: Equatable, Sendable {
    let uploadID: String
    let assetID: String
    let partSize: UInt64
    let partCount: UInt32
    let uploadedParts: Set<UInt32>
    let completed: Bool
}

func validateAssetUploadProgress(
    _ progress: AssetUploadProgress,
    expectedSize: UInt64
) throws -> ValidatedAssetUploadProgress {
    guard !progress.id.isEmpty, progress.id != "index",
          progress.id.utf8.count <= 256,
          !progress.assetID.isEmpty, progress.assetID != "index",
          progress.assetID.utf8.count <= 256,
          !progress.aborted,
          progress.partSize > 0, progress.partSize <= 16 * 1024 * 1024,
          expectedSize > 0
    else { throw BasstokTransportError.invalidResponse }
    let partCount = ((expectedSize - 1) / progress.partSize) + 1
    guard partCount <= 4_096 else {
        throw BasstokTransportError.payloadTooLarge
    }
    let uploadedParts = Set(progress.uploadedParts)
    guard uploadedParts.count == progress.uploadedParts.count,
          uploadedParts.allSatisfy({ $0 > 0 && UInt64($0) <= partCount })
    else { throw BasstokTransportError.invalidResponse }
    return ValidatedAssetUploadProgress(
        uploadID: progress.id,
        assetID: progress.assetID,
        partSize: progress.partSize,
        partCount: UInt32(partCount),
        uploadedParts: uploadedParts,
        completed: progress.completed
    )
}

enum ForegroundEventScope: Equatable, Sendable {
    case content(StoryDestination)
    case chat(ChatLocator)
    case member(String)
}

struct ForegroundSignal: Equatable, Sendable {
    let type: String
    let cursor: String?
    var chatID: ChatLocator? = nil
    var messageID: String? = nil
    var commentID: String? = nil
}

struct ServerSentEventDecoder {
    private struct ReactionTarget: Decodable {
        let ownerAccountID: String?
        let chatID: String?
        let messageID: String?
        let commentID: String?
        enum CodingKeys: String, CodingKey { case ownerAccountID = "owner_account_id", chatID = "chat_id", messageID = "message_id", commentID = "comment_id" }
    }

    private var eventType = ""
    private var eventCursor: String?
    private var blockSize = 0

    mutating func consume(_ line: String) throws -> ForegroundSignal? {
        blockSize += line.utf8.count
        guard blockSize <= 64 * 1024 else { throw BasstokTransportError.invalidResponse }
        if line.isEmpty { return finishEvent() }
        if line.hasPrefix("event:") {
            eventType = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("id:") {
            eventCursor = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            // Foundation's AsyncLineSequence does not surface SSE's empty
            // separator line until more bytes arrive. Basstok emits exactly
            // one data line per signal, so it is the reliable record boundary.
            if ["reaction", "message", "chat", "typing", "call", "read-receipt", "access-revoked", "resource-unavailable"].contains(eventType) {
                let target = try JSONDecoder().decode(ReactionTarget.self, from: Data(line.dropFirst(5).utf8))
                guard (target.chatID == nil) == (target.ownerAccountID == nil),
                      eventType != "reaction" || (target.chatID == nil) == (target.messageID == nil),
                      target.chatID == nil || target.commentID == nil,
                      [target.ownerAccountID, target.chatID, target.messageID, target.commentID].compactMap({ $0 }).allSatisfy({
                          !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("\0")
                      }) else { throw BasstokTransportError.invalidResponse }
                let chat = target.chatID.flatMap { chatID in target.ownerAccountID.map { ChatLocator(ownerAccountID: $0, chatID: chatID) } }
                return finishEvent(chatID: chat, messageID: target.messageID, commentID: target.commentID)
            }
            return finishEvent()
        }
        return nil
    }

    private mutating func finishEvent(chatID: ChatLocator? = nil, messageID: String? = nil, commentID: String? = nil) -> ForegroundSignal? {
        defer {
            eventType = ""
            eventCursor = nil
            blockSize = 0
        }
        guard !eventType.isEmpty || eventCursor != nil else { return nil }
        return ForegroundSignal(type: eventType, cursor: eventCursor, chatID: chatID, messageID: messageID, commentID: commentID)
    }
}

struct ScheduledBatch: Decodable, Equatable, Sendable, Identifiable {
    struct Item: Decodable, Equatable, Sendable {
        struct Operation: Decodable, Equatable, Sendable {
            enum Body: Equatable, Sendable {
                case mailboxEmail(MailboxSendInput)
                case message(MessageMutation)
            }
            let method: String
            let path: String
            let body: Body
            let idempotencyKey: String
            let ownerAccountID: String?
            let chatID: String?
            enum CodingKeys: String, CodingKey {
                case method, path, body, idempotencyKey = "idempotency_key", ownerAccountID = "owner_account_id"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                method = try values.decode(String.self, forKey: .method)
                path = try values.decode(String.self, forKey: .path)
                idempotencyKey = try values.decode(String.self, forKey: .idempotencyKey)
                ownerAccountID = try values.decodeIfPresent(String.self, forKey: .ownerAccountID)
                if method == "POST", path == "/api/v1/mailbox/send", ownerAccountID == nil {
                    chatID = nil
                    body = .mailboxEmail(try values.decode(MailboxSendInput.self, forKey: .body))
                    return
                }
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard method == "POST", parts.count == 6,
                      parts[0].isEmpty, parts[1] == "api", parts[2] == "v1", parts[3] == "chats",
                      !parts[4].isEmpty, parts[4].utf8.count <= 256,
                      parts[4].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                          (48...57).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }),
                      parts[4] != ".", parts[4] != "..",
                      ownerAccountID.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true else {
                    throw BasstokTransportError.invalidResponse
                }
                chatID = String(parts[4])
                guard parts[5] == "messages" else { throw BasstokTransportError.invalidResponse }
                body = .message(try values.decode(MessageMutation.self, forKey: .body))
            }

            var mailboxEmail: MailboxSendInput? {
                if case let .mailboxEmail(input) = body { input } else { nil }
            }

            var message: MessageMutation? {
                if case let .message(input) = body { input } else { nil }
            }
        }
        let executeAt: String
        let request: Operation
        enum CodingKeys: String, CodingKey { case executeAt = "execute_at", request }
    }
    struct Result: Decodable, Equatable, Sendable {
        let status: Int
        let resourceID: String?
        let emailSequence: UInt64?
        enum CodingKeys: String, CodingKey { case status, resourceID = "resource_id", emailSequence = "email_sequence" }
    }
    enum Work: Decodable, Equatable, Sendable {
        case api, protonCopy
        enum CodingKeys: String, CodingKey { case type }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            switch try values.decode(String.self, forKey: .type) {
            case "api": self = .api
            case "proton_copy": self = .protonCopy
            default: throw BasstokTransportError.invalidResponse
            }
        }
    }
    let id: String
    let work: Work
    let requests: [Item]
    let results: [Result]
    let attempts: Int
    let retryAt: String?
    let pausedAt: String?
    let completedAt: String?
    let cancelledAt: String?
    var isMailboxEmail: Bool { work == .api && !requests.isEmpty && requests.allSatisfy { $0.request.mailboxEmail != nil } }
    var sendAt: Date? { requests.first.flatMap { ISO8601DateFormatter().date(from: $0.executeAt) } }
    enum CodingKeys: String, CodingKey {
        case id, work, requests, results, attempts, retryAt = "retry_at", pausedAt = "paused_at"
        case completedAt = "completed_at", cancelledAt = "cancelled_at"
    }

    func messageChat(sourceAccountID: String) -> ChatLocator? {
        guard work == .api, requests.count == 1, let request = requests.first?.request, request.message != nil, let chatID = request.chatID else { return nil }
        return ChatLocator(ownerAccountID: request.ownerAccountID ?? sourceAccountID, chatID: chatID)
    }

    func pendingMailboxEmail(mailbox: Mailbox, from: String) throws -> PendingMailboxEmail {
        guard work == .api, mailbox.isValid, UUID(uuidString: id)?.uuidString.lowercased() == id,
              attempts >= 0, results.count <= 1, requests.count == 1,
              let item = requests.first, let input = item.request.mailboxEmail,
              item.request.path == "/api/v1/mailbox/send", item.request.idempotencyKey == (input.draft?.creationID ?? id),
              input.isValid, let sendAt else { throw BasstokTransportError.invalidResponse }
        var pending = PendingMailboxEmail(id: id, mailbox: mailbox, input: input,
            from: from, createdAt: sendAt, undoUntil: sendAt)
        pending.submitted = input; pending.scheduleAt = sendAt
        if attempts > 0 || pausedAt != nil { pending.status = .needsCheck }
        return pending
    }
}

struct OfficialPostsSourceChanged: Error {}

private final class NoHTTPRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// The coarse platform header
// belongs only to Basstok API requests. Preserve
// the ordinary redirect behavior, but never carry it onto external/media URLs.
final class BasstokPlatformRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = BasstokPlatformRedirects()

    static func request(_ proposed: URLRequest, from original: URL?) -> URLRequest {
        var redirected = proposed
        if let original, let target = proposed.url,
           original.scheme == target.scheme, original.host == target.host,
           original.port == target.port, target.user == nil, target.password == nil,
           target.path.hasPrefix("/api/v1/") { return redirected }
        redirected.setValue(nil, forHTTPHeaderField: "X-Basstok-Platform")
        return redirected
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Self.request(request, from: task.originalRequest?.url))
    }
}

actor BasstokAPI {
    // URLSession owns content-coding
    // negotiation and decoding for this OS; do not override Accept-Encoding.
    private let session: URLSession
    private let authorizationConfigurationSuspension: (@Sendable () async -> Void)?
    private let phoneDevice: any PhoneDeviceAttesting
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private(set) var baseURL: URL?
    private(set) var accountID: String?
    private(set) var bearerToken: String?
    private var authorizationContext: APIAuthorizationContext?
    private var publicReadOnly = false
    private var isSavedAccountSession = false
    private let personalCustodySessionIdentity = UUID()
    // Sensitive signed-out operations use neither ambient credentials nor redirects.
    private static let credentialFreeSession: URLSession = {
        let configuration: URLSessionConfiguration
        configuration = .ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoHTTPRedirects(), delegateQueue: nil)
    }()

    init(
        session: URLSession? = nil,
        authorizationConfigurationSuspension: (@Sendable () async -> Void)? = nil,
        phoneDevice: any PhoneDeviceAttesting = ApplePhoneDevice.shared
    ) {
        self.authorizationConfigurationSuspension = authorizationConfigurationSuspension
        var device = phoneDevice
        if let session {
            self.session = session
        } else {
            self.session = .shared
        }
        self.phoneDevice = device
        decoder = JSONDecoder()
        encoder = JSONEncoder()
    }

    @discardableResult
    func configure(
        connection: AccountConnection,
        bearerToken: String?,
        authorizationContext: APIAuthorizationContext? = nil
    ) async throws -> AccountConnection {
        let canonicalConnection = try Self.canonicalConnection(connection)
        await authorizationConfigurationSuspension?()
        guard admits(authorizationContext) else { return canonicalConnection }
        baseURL = canonicalConnection.baseURL
        accountID = connection.accountID
        self.bearerToken = bearerToken
        self.authorizationContext = authorizationContext
        return canonicalConnection
    }

    private init(capturedSession: URLSession, baseURL: URL?, accountID: String?,
                 bearerToken: String?, authorizationContext: APIAuthorizationContext?, phoneDevice: any PhoneDeviceAttesting,
                 publicReadOnly: Bool = false, isSavedAccountSession: Bool = false) {
        session = capturedSession
        authorizationConfigurationSuspension = nil
        self.phoneDevice = phoneDevice
        decoder = JSONDecoder()
        encoder = JSONEncoder()
        self.baseURL = baseURL
        self.accountID = accountID
        self.bearerToken = bearerToken
        self.authorizationContext = authorizationContext
        self.publicReadOnly = publicReadOnly
        self.isSavedAccountSession = isSavedAccountSession
    }

    func capturedSession() throws -> BasstokAPI {
        try requireCurrentAuthorizationContext()
        return BasstokAPI(capturedSession: session, baseURL: baseURL, accountID: accountID,
                          bearerToken: bearerToken, authorizationContext: authorizationContext, phoneDevice: phoneDevice,
                          publicReadOnly: publicReadOnly)
    }

    // A captured read adapter, not another signed-in client or session owner.
    static func officialPostsSession(source: OfficialPostsSource? = nil) async throws -> BasstokAPI {
        let client = BasstokAPI(capturedSession: credentialFreeSession, baseURL: OfficialPostsSource.origin,
            accountID: source?.accountID, bearerToken: nil, authorizationContext: nil,
            phoneDevice: ApplePhoneDevice.shared, publicReadOnly: true)
        try await client.discoverOfficialPostsAccount(expected: source?.accountID)
        return client
    }

    private func discoverOfficialPostsAccount(expected: String?) async throws {
        let data = try await request("api/v1/context", authenticated: false, timeout: 5, maximumResponseBytes: 8192)
        let context = try decoder.decode(AccountContext.self, from: data)
        guard ActivityPush.validReference(context.accountID) else { throw BasstokTransportError.invalidResponse }
        guard expected == nil || expected == context.accountID,
              try Self.normalizeCommunityAddress(context.authenticationOrigin, allowLocalHTTP: false) == OfficialPostsSource.origin
        else { throw OfficialPostsSourceChanged() }
        accountID = context.accountID
    }

    func officialPostsSource() throws -> OfficialPostsSource {
        guard publicReadOnly, let accountID else { throw BasstokTransportError.invalidResponse }
        return .init(accountID: accountID)
    }

    func savedAccountSession(connection: AccountConnection, token: String) throws -> BasstokAPI {
        let canonical = try Self.canonicalConnection(connection)
        return BasstokAPI(capturedSession: session, baseURL: canonical.baseURL, accountID: canonical.accountID,
                          bearerToken: token, authorizationContext: nil, phoneDevice: phoneDevice, isSavedAccountSession: true)
    }

    func validateSavedAccount(memberID: String) async throws {
        let context: AccountContext = try decoder.decode(AccountContext.self,
            from: await request("api/v1/context", authenticated: false, timeout: 5))
        guard context.accountID == accountID,
              try Self.normalizeCommunityAddress(context.authenticationOrigin, allowLocalHTTP: Self.allowsLocalHTTP) == baseURL else {
            throw BasstokTransportError.invalidResponse
        }
        let principal = try decoder.decode(Principal.self, from: await request("api/v1/auth/session", timeout: 5))
        guard principal.memberID == memberID else { throw BasstokTransportError.invalidResponse }
    }

    static func canonicalConnection(
        _ connection: AccountConnection
    ) throws -> AccountConnection {
        AccountConnection(
            baseURL: try normalizeCommunityAddress(
                connection.baseURL.absoluteString,
                allowLocalHTTP: allowsLocalHTTP
            ),
            accountID: connection.accountID,
            account: connection.account
        )
    }

    func updateBearerToken(
        _ token: String?, authorizationContext: APIAuthorizationContext? = nil
    ) {
        guard admits(authorizationContext) else { return }
        bearerToken = token
        self.authorizationContext = authorizationContext
    }

    func clearAuthorizationContext(_ authorizationContext: APIAuthorizationContext) {
        guard admits(authorizationContext) else { return }
        baseURL = nil
        accountID = nil
        bearerToken = nil
        self.authorizationContext = authorizationContext
    }

    @MainActor
    static func withAuthorizationContext<Result: Sendable>(
        _ authorizationContextID: UUID,
        operation: @MainActor @Sendable () async throws -> Result
    ) async rethrows -> Result {
        try await APIAuthorizationTaskContext.$id.withValue(
            authorizationContextID,
            operation: operation
        )
    }

    func discover(_ enteredAddress: String) async throws -> AccountConnection {
        let normalized = try Self.normalizeCommunityAddress(
            enteredAddress,
            allowLocalHTTP: Self.allowsLocalHTTP
        )
        let context: AccountContext = try await get(
            "api/v1/context",
            authenticated: false,
            baseURL: normalized
        )
        let authenticationOrigin = try Self.normalizeCommunityAddress(context.authenticationOrigin,
            allowLocalHTTP: Self.allowsLocalHTTP)
        if authenticationOrigin != normalized {
            let canonical: AccountContext = try await get("api/v1/context", authenticated: false,
                baseURL: authenticationOrigin)
            guard canonical.accountID == context.accountID,
                  canonical.authenticationOrigin == context.authenticationOrigin else {
                throw BasstokTransportError.invalidResponse
            }
        }
        let account: Account?
        do {
            let visible: Account = try await get(
                "api/v1/account",
                authenticated: false,
                baseURL: authenticationOrigin
            )
            guard visible.id == context.accountID else {
                throw BasstokTransportError.invalidResponse
            }
            account = visible
        } catch let error as BasstokAPIError
            where error.status == 401 || error.status == 403 {
            account = nil
        }
        return AccountConnection(
            baseURL: authenticationOrigin,
            accountID: context.accountID,
            account: account
        )
    }

    func account() async throws -> Account {
        let account: Account = try await get("api/v1/account")
        guard account.id == accountID else {
            throw BasstokTransportError.invalidResponse
        }
        return account
    }

    func managedAccount() async throws -> Account {
        let value: Account = try await get("api/v1/account/management")
        guard value.id == accountID else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func membershipInvitations() async throws -> [MembershipInvitation] {
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/account/invitations")
        let result = try decoder.decode([MembershipInvitation].self, from: data)
        guard result.count <= 64, Set(result.map(\.id)).count == result.count else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func issueMembershipInvitation() async throws -> IssuedMembershipInvitation {
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/account/invitations", method: "POST")
        return try decoder.decode(IssuedMembershipInvitation.self, from: data)
    }

    func revokeMembershipInvitation(_ id: String) async throws {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        _ = try await captured.request("api/v1/account/invitations/" + id, method: "DELETE")
    }

    // Acceptance does not certify physical cleanup.
    func deleteAccount(_ name: String, statusProofDigest: String? = nil) async throws {
        var body = ["confirmation_name": name]
        body["status_proof_sha256"] = statusProofDigest
        let result: [String: String] = try await jsonRequest("api/v1/account", method: "DELETE", body: body)
        guard result["status"] == "deleting" else { throw BasstokTransportError.invalidResponse }
    }

    enum AccountDeletionStatus: String, Decodable, Sendable { case pending, complete }

    static func accountDeletionStatus(_ handle: AccountDeletionHandle) async throws -> AccountDeletionStatus {
        guard handle.valid else { throw BasstokTransportError.invalidResponse }
        let client = BasstokAPI(capturedSession: credentialFreeSession, baseURL: OfficialPostsSource.origin,
            accountID: nil, bearerToken: nil, authorizationContext: nil, phoneDevice: ApplePhoneDevice.shared)
        return try await client.readAccountDeletionStatus(handle)
    }

    private func readAccountDeletionStatus(_ handle: AccountDeletionHandle) async throws -> AccountDeletionStatus {
        struct Status: Decodable { let status: AccountDeletionStatus }
        let response = try await request("api/v1/account/deletion-status", method: "POST", body: try encoder.encode(handle),
            contentType: "application/json", authenticated: false, timeout: 10, maximumResponseBytes: 64)
        return try decoder.decode(Status.self, from: response).status
    }

    func renameAccount(_ name: String) async throws -> Account {
        try await jsonRequest("api/v1/account", method: "PUT", body: ["name": name])
    }

    // Picture edits never replace the name.
    func setAccountPicture(_ assetID: String?) async throws -> Account {
        struct Selection: Encodable {
            let assetID: String?
            enum CodingKeys: String, CodingKey { case assetID = "picture_asset_id" }
            func encode(to encoder: Encoder) throws {
                var values = encoder.container(keyedBy: CodingKeys.self)
                try values.encode(assetID, forKey: .assetID)
            }
        }
        if let assetID, UUID(uuidString: assetID)?.uuidString.lowercased() != assetID {
            throw BasstokTransportError.invalidResponse
        }
        let value: Account = try await jsonRequest("api/v1/account", method: "PUT", body: Selection(assetID: assetID))
        guard value.id == accountID, value.pictureAssetID == assetID else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func uploadAccountPicture(_ data: Data) async throws -> Asset {
        guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let source = try capturedSession()
        let bytes = try await source.request("api/v1/assets", method: "POST", query: [
            .init(name: "name", value: "Community photo"), .init(name: "media_type", value: "image/jpeg")
        ], body: data, contentType: "application/octet-stream", headers: ["Idempotency-Key": StableIdentity.uuid()], timeout: 120)
        let value = try decoder.decode(Asset.self, from: bytes)
        guard UUID(uuidString: value.id) != nil, value.mediaType == "image/jpeg",
              value.size == UInt64(data.count), value.memberImage == nil else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func communityEmail() async throws -> AccountEmailSettings {
        try await get("api/v1/account/email")
    }

    func checkEmailDNS(_ input: EmailDNSCheck) async throws -> EmailDNSObservation {
        try await jsonRequest("api/v1/account/email/dns-check", method: "POST", body: input)
    }

    func cloudflareConnection(_ claim: DNSClaim) async throws -> CloudflareConnection {
        let result: CloudflareConnection = try await get(cloudflarePath(claim))
        return try result.validated()
    }
    func beginCloudflare(_ claim: DNSClaim) async throws -> CloudflareAuthorizationStart {
        let result: CloudflareAuthorizationStart = try await jsonRequest(cloudflarePath(claim),
            method: "POST", body: ["generation": claim.generation])
        _ = try result.validatedURLs()
        return result
    }
    func completeCloudflare(_ claim: DNSClaim, authorizationID: String) async throws -> CloudflareConnection {
        guard CloudflareAuthorization.validID(authorizationID) else { throw BasstokTransportError.invalidResponse }
        let result: CloudflareConnection = try await jsonRequest(cloudflarePath(claim) + "/complete",
            method: "POST", body: ["authorization_id": authorizationID])
        return try result.validated()
    }
    func disconnectCloudflare(_ claim: DNSClaim) async throws -> CloudflareConnection {
        let bytes = try await request(cloudflarePath(claim), method: "DELETE")
        guard let result = try? decoder.decode(CloudflareConnection.self, from: bytes) else {
            throw BasstokTransportError.invalidResponse
        }
        return try result.validated()
    }
    func verifyCloudflare(_ claim: DNSClaim) async throws -> DNSClaims {
        try await jsonRequest(cloudflarePath(claim) + "/verify", method: "POST", body: ["generation": claim.generation])
    }
    func inspectCloudflareDNS(_ claim: DNSClaim) async throws -> CloudflareDNSInspection {
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records",
            method: "POST", body: ["generation": claim.generation])
        return try result.validated(for: claim)
    }
    func assignCloudflareDNS(_ claim: DNSClaim, record: CloudflareDNSRecord) async throws -> CloudflareDNSInspection {
        struct Input: Encodable { let generation: UInt64; let record: CloudflareDNSRecord }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/assign",
            method: "POST", body: Input(generation: claim.generation, record: record))
        return try result.validated(for: claim)
    }
    func previewCloudflareNativeDNS(_ claim: DNSClaim) async throws -> CloudflareNativeDNSPreview {
        let result: CloudflareNativeDNSPreview = try await jsonRequest(cloudflarePath(claim) + "/native-preview",
            method: "POST", body: ["generation": claim.generation])
        return try result.validated(for: claim)
    }
    func prepareCloudflareNativeDNS(_ claim: DNSClaim, preview: CloudflareNativeDNSPreview) async throws {
        _ = try preview.validated(for: claim)
        struct Input: Encodable { let generation: UInt64; let source_revision: String }
        let result: DNSZone = try await jsonRequest(cloudflarePath(claim) + "/native-prepare", method: "POST",
            body: Input(generation: claim.generation, source_revision: preview.source_revision))
        guard result == preview.zone else { throw BasstokTransportError.invalidResponse }
    }
    func releaseCloudflareDNS(_ claim: DNSClaim, assignmentID: String) async throws -> CloudflareDNSInspection {
        struct Input: Encodable { let generation: UInt64; let assignment_id: String }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/release",
            method: "POST", body: Input(generation: claim.generation, assignment_id: assignmentID))
        return try result.validated(for: claim)
    }

    func updateCloudflareDNS(_ claim: DNSClaim, assignment: CloudflareDNSAssignment, record: CloudflareDNSRecord) async throws -> CloudflareDNSInspection {
        struct Input: Encodable { let generation: UInt64; let assignment_id: String; let revision: UInt64; let record: CloudflareDNSRecord }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/update", method: "POST",
            body: Input(generation: claim.generation, assignment_id: assignment.id, revision: assignment.revision, record: record))
        return try result.validated(for: claim)
    }

    func deleteCloudflareDNS(_ claim: DNSClaim, assignment: CloudflareDNSAssignment) async throws -> CloudflareDNSInspection {
        struct Input: Encodable { let generation: UInt64; let assignment_id: String; let revision: UInt64 }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/delete", method: "POST",
            body: Input(generation: claim.generation, assignment_id: assignment.id, revision: assignment.revision))
        return try result.validated(for: claim)
    }
    func reconcileCloudflareDNS(_ claim: DNSClaim, assignment: CloudflareDNSAssignment) async throws -> CloudflareDNSInspection {
        guard let pending = assignment.pending_update else { throw BasstokTransportError.invalidResponse }
        struct Input: Encodable { let generation: UInt64; let assignment_id: String; let update_id: String }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/reconcile", method: "POST",
            body: Input(generation: claim.generation, assignment_id: assignment.id, update_id: pending.id))
        return try result.validated(for: claim)
    }

    func createCloudflareDNS(_ claim: DNSClaim, record: CloudflareDNSRecordInput) async throws -> CloudflareDNSInspection {
        guard record.valid(apex: claim.apex), !(record.type == "NS" && record.name == claim.apex) else {
            throw BasstokTransportError.invalidResponse
        }
        struct Input: Encodable { let generation: UInt64; let record: CloudflareDNSRecordInput }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/create",
            method: "POST", body: Input(generation: claim.generation, record: record))
        return try result.validated(for: claim)
    }
    func reconcileCloudflareCreation(_ claim: DNSClaim, creation: CloudflareDNSCreation) async throws -> CloudflareDNSInspection {
        struct Input: Encodable { let generation: UInt64; let creation_id: String }
        let result: CloudflareDNSInspection = try await jsonRequest(cloudflarePath(claim) + "/records/reconcile-creation",
            method: "POST", body: Input(generation: claim.generation, creation_id: creation.id))
        return try result.validated(for: claim)
    }
    private func cloudflarePath(_ claim: DNSClaim) -> String {
        "api/v1/account/dns/claims/\(Self.pathSegment(claim.id))/cloudflare"
    }

    func dnsClaims() async throws -> DNSClaims {
        let result: DNSClaims = try await get("api/v1/account/dns/claims")
        guard result.claims.count <= 4 else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func domainMail(_ claim: DNSClaim, action: DomainMailAction) async throws -> DomainMailState {
        let path = "api/v1/account/dns/claims/\(Self.pathSegment(claim.id))/mail"
        let result: DomainMailState
        switch action {
        case .read: result = try await get(path)
        case .check:
            let bytes = try await request(path + "/check", method: "POST", timeout: 120)
            result = try decoder.decode(DomainMailState.self, from: bytes)
        case let .switchIncoming(input): result = try await jsonRequest(path + "/switch", method: "POST", body: input, timeout: 120)
        }
        return try result.validated(for: claim)
    }
    func domainAvailability(_ domain: String) async throws -> DomainAvailability {
        guard DNSRecord.validName(domain), domain.utf8.count <= 253 else { throw BasstokTransportError.invalidResponse }
        let result: DomainAvailability = try await get("api/v1/account/domains/availability",
            query: [URLQueryItem(name: "domain", value: domain)])
        return try result.validated(for: domain)
    }
    func dnsZones() async throws -> DNSZones {
        let result: DNSZones = try await get("api/v1/account/dns/zones")
        guard result.zones.count <= 4, result.nativeNameservers.count <= 8,
              result.nativeNameservers.allSatisfy({ DNSRecord.validName($0) }),
              result.zones.allSatisfy({ DNSDraft(zone: $0).bounded }) else { throw BasstokTransportError.invalidResponse }
        return result
    }
    func createDNSClaim(apex: String) async throws -> DNSClaims {
        guard DNSRecord.validName(apex), apex.utf8.count <= 244 else { throw BasstokTransportError.invalidResponse }
        return try await jsonRequest("api/v1/account/dns/claims", method: "POST", body: ["apex": apex])
    }
    func verifyDNSClaim(_ claim: DNSClaim) async throws -> DNSClaims {
        try await jsonRequest("api/v1/account/dns/claims/\(Self.pathSegment(claim.id))/verify",
                              method: "POST", body: ["generation": claim.generation])
    }

    func cancelDNSClaim(_ claim: DNSClaim) async throws -> DNSClaims {
        guard claim.generation > 0, claim.state == .pending || claim.state == .verified else {
            throw BasstokTransportError.invalidResponse
        }
        let result: DNSClaims = try await jsonRequest("api/v1/account/dns/claims/\(Self.pathSegment(claim.id))/cancel",
            method: "POST", body: ["generation": claim.generation])
        guard result.claims.count <= 4, !result.claims.contains(where: { $0.id == claim.id }) else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }
    func saveDNSDraft(_ draft: DNSDraft) async throws -> DNSZone {
        guard draft.bounded, !draft.requiresReload else { throw BasstokTransportError.invalidResponse }
        if let revision = draft.revision {
            return try await jsonRequest("api/v1/account/dns/zones/\(Self.pathSegment(draft.id))/records",
                method: "PUT", body: DNSReplacement(revision: revision, records: draft.records))
        }
        return try await jsonRequest("api/v1/account/dns/claims/\(Self.pathSegment(draft.id))/prepare",
            method: "POST", body: DNSPublication(generation: draft.generation, records: draft.records))
    }
    func publishDNSZone(_ zone: DNSZone) async throws -> DNSZone {
        guard zone.hosting == .native, DNSDraft(zone: zone).bounded else { throw BasstokTransportError.invalidResponse }
        return try await jsonRequest("api/v1/account/dns/claims/\(Self.pathSegment(zone.id))/native",
            method: "POST", body: DNSPublication(generation: zone.generation, records: zone.records))
    }
    func setNotificationsPaused(_ paused: Bool) async throws -> Account {
        try await jsonRequest("api/v1/account/notifications", method: "PUT", body: ["paused": paused])
    }


    func checkCommunityEmail(_ input: AccountEmailInput) async throws {
        let result: ConnectionCheckResult = try await jsonRequest(
            "api/v1/account/email/verify", method: "POST", body: input)
        guard result.verified else { throw BasstokTransportError.invalidResponse }
    }

    func saveCommunityEmail(_ input: AccountEmailInput) async throws -> AccountEmailSettings {
        try await jsonRequest("api/v1/account/email", method: "PUT", body: input)
    }

    func accountStorage() async throws -> AccountStorage {
        try await get("api/v1/account/storage")
    }

    func checkAccountStorage(_ input: CustomerStorageInput) async throws {
        let result: ConnectionCheckResult = try await jsonRequest(
            "api/v1/account/storage/verify", method: "POST", body: input)
        guard result.verified else { throw BasstokTransportError.invalidResponse }
    }

    func activateAccountStorage(_ input: CustomerStorageInput) async throws -> AccountStorage {
        try await jsonRequest("api/v1/account/storage/activate", method: "POST", body: input)
    }

    func resumeAccountStorage() async throws -> AccountStorage {
        let response = try await request("api/v1/account/storage/resume", method: "POST")
        do { return try decoder.decode(AccountStorage.self, from: response) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func members(offset: UInt64 = 0) async throws -> ResourcePage<Member> {
        try await get("api/v1/members", query: pageQuery(offset: offset, limit: 50))
    }


    func passkeyOptions(_ purpose: PasskeyPurpose, input: PasskeyOptionsRequest) async throws -> PasskeyOptions {
        try await jsonRequest("api/v1/auth/\(purpose.rawValue)/options", method: "POST",
                              body: input, authenticated: purpose == .passkeys)
    }

    func completePasskey(_ purpose: PasskeyPurpose, input: PasskeyCompletion) async throws -> SessionResponse {
        try await jsonRequest("api/v1/auth/\(purpose.rawValue)/complete", method: "POST",
                              body: input, authenticated: false)
    }

    func completeRecovery(_ input: PasskeyCompletion) async throws {
        _ = try await request("api/v1/auth/recovery/complete", method: "POST",
                              body: encoder.encode(input), contentType: "application/json", authenticated: false)
    }

    func requestRecovery(email: String) async throws {
        _ = try await request("api/v1/auth/recovery/request", method: "POST",
                              body: encoder.encode(["email": email]), contentType: "application/json", authenticated: false)
    }

    func verifyRecoveryEmail(email: String, activateManager: Bool = false) async throws {
        try await jsonNoContent("api/v1/auth/recovery-email/verification", method: "POST",
            body: RecoveryEmailVerification(email: email, activate_manager: activateManager))
    }

    func join(_ input: EnrollmentRequest) async throws -> SessionResponse {
        try await jsonRequest("api/v1/auth/join", method: "POST", body: input, authenticated: false)
    }

    func completeCreation(_ input: EnrollmentRequest, atHostingAccount: Bool = false) async throws -> SessionResponse {
        try requireCurrentAuthorizationContext()
        return try await jsonRequest("api/v1/basstoks", method: "POST", body: input, authenticated: false,
            baseURL: atHostingAccount ? URL(string: "https://basstok.com") : nil)
    }

    func completeFounder(completionToken: String) async throws -> SessionResponse {
        try await jsonRequest("api/v1/auth/founder/complete", method: "POST",
            body: ["completion_token": completionToken], authenticated: false)
    }

    func addPasskey(_ input: PasskeyCompletion) async throws {
        try await jsonNoContent("api/v1/auth/passkeys/complete", method: "POST", body: input)
    }

    func requestEmailSignIn(email: String, completionToken: String) async throws {
        _ = try await request("api/v1/auth/email-sign-in/request", method: "POST",
            body: encoder.encode(["email": email, "completion_token": completionToken]),
            contentType: "application/json", authenticated: false)
    }

    func requestPhoneRecovery(number: String, completion: String,
                              voiceCallerIDConsent: Bool = false) async throws -> PhoneRecoveryChallenge {
        struct Body: Encodable {
            let phone_number: String
            let completion_token: String
            let voice_caller_id_consent: Bool
            let device_proof: PhoneDeviceProof
        }
        let proof = try await phoneDeviceProof(path: "/api/v1/auth/phone-recovery/request",
            number: number, channel: "sms", binding: completion, voiceCallerIDConsent: voiceCallerIDConsent)
        return try await jsonRequest("api/v1/auth/phone-recovery/request", method: "POST",
            body: Body(phone_number: number, completion_token: completion,
                voice_caller_id_consent: voiceCallerIDConsent, device_proof: proof), authenticated: false)
    }

    private func phoneDeviceProof(path: String, number: String, channel: String, binding: String,
                                  voiceCallerIDConsent: Bool = false) async throws -> PhoneDeviceProof {
        guard let origin = baseURL else { throw BasstokTransportError.invalidResponse }
        let context = authorizationContext
        let hash = try PhoneDeviceChallenge.requestHash(origin: origin, path: path,
            number: number, channel: channel, binding: binding, voiceCallerIDConsent: voiceCallerIDConsent)
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard origin == baseURL, context == authorizationContext else { throw CancellationError() }
            let key = try await phoneDevice.keyID()
            guard origin == baseURL, context == authorizationContext else { throw CancellationError() }
            let data = try await request("api/v1/auth/phone-device/challenge", method: "POST",
                body: encoder.encode(["key_id": key, "request_hash": hash]), contentType: "application/json",
                authenticated: false, baseURL: URL(string: "https://basstok.com")!)
            let challenge = try decoder.decode(PhoneDeviceChallenge.self, from: data)
            try Task.checkCancellation()
            guard origin == baseURL, context == authorizationContext else { throw CancellationError() }
            do {
                let proof = try await phoneDevice.proof(keyID: key, challenge: challenge)
                try Task.checkCancellation()
                guard origin == baseURL, context == authorizationContext else { throw CancellationError() }
                return proof
            } catch let error as DCError where error.code == .invalidKey && attempt == 0 {
                try Task.checkCancellation()
                guard origin == baseURL, context == authorizationContext else { throw CancellationError() }
            }
        }
        throw BasstokTransportError.phoneDeviceVerificationUnavailable
    }

    func verifyPhoneRecovery(challenge: String, completion: String, code: String) async throws -> PhoneRecoveryAccounts {
        guard MemberPhone.validCode(code) else { throw BasstokTransportError.invalidResponse }
        return try await jsonRequest("api/v1/auth/phone-recovery/verify", method: "POST",
            body: ["verification_id": challenge, "completion_token": completion, "code": code], authenticated: false)
    }

    func recoverPhoneSession(challenge: String, completion: String, accountID: String) async throws -> SessionResponse {
        try await jsonRequest("api/v1/auth/phone-recovery/session", method: "POST",
            body: ["verification_id": challenge, "completion_token": completion, "account_id": accountID], authenticated: false)
    }

    func completeEmailSignIn(token: String, completionToken: String) async throws -> SessionResponse {
        try await jsonRequest("api/v1/auth/email-sign-in/complete", method: "POST",
            body: ["token": token, "completion_token": completionToken], authenticated: false)
    }

    func inspectBrowserSignIn(_ command: BrowserSignInCommand) async throws -> BrowserSignInInspection {
        let (data, response) = try await browserSignInRequest(command, action: .inspect)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        return try decoder.decode(BrowserSignInInspection.self, from: data)
    }

    func approveBrowserSignIn(_ command: BrowserSignInCommand) async throws {
        let (data, response) = try await browserSignInRequest(command, action: .approve)
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else {
            throw BasstokTransportError.invalidResponse
        }
    }

    private enum BrowserSignInAction: String { case inspect, approve }

    private func browserSignInRequest(_ command: BrowserSignInCommand, action: BrowserSignInAction) async throws -> (Data, URLResponse) {
        struct Body: Encodable { let code: String }
        guard baseURL == command.origin, accountID != nil, bearerToken != nil else {
            throw BrowserSignInCommand.Failure.accountUnavailable
        }
        let body = try encoder.encode(Body(code: command.code))
        guard body.count <= 256 else { throw BrowserSignInCommand.Failure.invalidCode }
        try Task.checkCancellation()
        return try await dataRequest("api/v1/auth/browser-link/" + action.rawValue, method: "POST",
            body: body, contentType: "application/json", timeout: 10, maximumResponseBytes: 4096,
            delegate: NoHTTPRedirects())
    }

    func applicationGrants(offset: UInt64) async throws -> ApplicationGrantPage {
        let (data, response) = try await dataRequest("api/v1/application-grants",
            query: [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "limit", value: "50")],
            maximumResponseBytes: 2 * 1024 * 1024, delegate: NoHTTPRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let page = try decoder.decode(ApplicationGrantPage.self, from: data)
        guard page.items.count <= 50, Set(page.items.map(\.id)).count == page.items.count,
              page.nextOffset.map({ $0 > offset && !page.items.isEmpty }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    func revokeApplicationGrant(_ grant: ApplicationGrant) async throws {
        guard grant.id != ".", grant.id != "..", !grant.id.isEmpty else { throw BasstokTransportError.invalidResponse }
        let (data, response) = try await dataRequest("api/v1/application-grants/" + Self.pathSegment(grant.id),
            method: "DELETE", maximumResponseBytes: 4096, delegate: NoHTTPRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else { throw BasstokTransportError.invalidResponse }
    }

    func inspectApplicationApproval(_ command: ApplicationApprovalCommand) async throws -> ApplicationApprovalInspection {
        let (data, response) = try await applicationApprovalRequest(command, action: .inspect)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        return try decoder.decode(ApplicationApprovalInspection.self, from: data)
    }

    func approveApplication(_ command: ApplicationApprovalCommand, inspection: ApplicationApprovalInspection) async throws {
        let (data, response) = try await applicationApprovalRequest(command, action: .approve,
            createTopics: inspection.createTopics)
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else { throw BasstokTransportError.invalidResponse }
    }

    private enum ApplicationApprovalAction: String { case inspect, approve }

    private struct ApplicationApprovalRequestBody: Encodable {
        let userCode: String
        let createTopics: Bool?

        enum CodingKeys: String, CodingKey {
            case userCode = "user_code"
            case createTopics = "create_topics"
        }
    }

    private func applicationApprovalRequest(_ command: ApplicationApprovalCommand,
        action: ApplicationApprovalAction, createTopics: Bool? = nil) async throws -> (Data, URLResponse) {
        guard baseURL == command.origin, accountID != nil, bearerToken != nil else {
            throw ApplicationApprovalCommand.Failure.differentAccount
        }
        let body = try encoder.encode(ApplicationApprovalRequestBody(userCode: command.userCode, createTopics: createTopics))
        try Task.checkCancellation()
        return try await dataRequest("api/v1/application-approvals/" + action.rawValue, method: "POST",
            body: body, contentType: "application/json", timeout: 10, maximumResponseBytes: 8192,
            delegate: NoHTTPRedirects())
    }

    func authenticationContext() async throws -> AccountContext {
        let context: AccountContext = try await get("api/v1/context", authenticated: false)
        guard context.accountID == accountID, !context.requiredTermsVersion.isEmpty else {
            throw BasstokTransportError.invalidResponse
        }
        return context
    }

    func personalCustodySignIn(at canonicalOrigin: URL) async throws -> (AccountConnection, BasstokAPI) {
        guard try Self.normalizeCommunityAddress(canonicalOrigin.absoluteString, allowLocalHTTP: false) == canonicalOrigin else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let destination = BasstokAPI(capturedSession: Self.credentialFreeSession, baseURL: canonicalOrigin,
            accountID: nil, bearerToken: nil, authorizationContext: nil, phoneDevice: phoneDevice, isSavedAccountSession: true)
        let accountID = try await destination.personalCustodyAccountID()
        let connection = AccountConnection(baseURL: canonicalOrigin, accountID: accountID, account: nil)
        let client = BasstokAPI(capturedSession: Self.credentialFreeSession, baseURL: canonicalOrigin,
            accountID: accountID, bearerToken: nil, authorizationContext: nil, phoneDevice: phoneDevice, isSavedAccountSession: true)
        return (connection, client)
    }

    func personalCustodyAccountID() async throws -> String {
        guard isSavedAccountSession, let origin = baseURL, origin.scheme == "https" else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let context: AccountContext = try await custodyRequest("api/v1/context", authenticated: false, limit: 8192)
        let selected = try Self.normalizeCommunityAddress(context.authenticationOrigin, allowLocalHTTP: false)
        guard custodyReference(context.accountID), accountID.map({ $0 == context.accountID }) ?? true,
              selected == origin else { throw PersonalCustodyHandoffError.contextChanged }
        return context.accountID
    }

    func beginPersonalCustodySignIn(_ pending: PendingEmailSignIn) async throws {
        guard accountID == (try await personalCustodyAccountID()), bearerToken == nil, baseURL == pending.origin else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let (_, response) = try await dataRequest("api/v1/auth/email-sign-in/request", method: "POST",
            body: encoder.encode(["email": pending.email, "completion_token": pending.completion]),
            contentType: "application/json", authenticated: false, headers: ["Cache-Control": "no-store"],
            maximumResponseBytes: 8192, allowCookies: false, delegate: NoHTTPRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 202 else { throw BasstokTransportError.invalidResponse }
    }

    func completePersonalCustodySignIn(_ entry: RecoveryEntry, pending: PendingEmailSignIn) async throws {
        guard accountID == (try await personalCustodyAccountID()), bearerToken == nil,
              pending.accepts(entry, currentOrigin: baseURL) else { throw PersonalCustodyHandoffError.contextChanged }
        let result: SessionResponse = try await custodyRequest("api/v1/auth/email-sign-in/complete",
            body: encoder.encode(["token": entry.token, "completion_token": pending.completion]),
            authenticated: false, limit: 8192)
        guard result.session_token == pending.completion else { throw BasstokTransportError.invalidResponse }
    }

    func personalCustodyContext() async throws -> PersonalCustodyContext {
        guard let origin = baseURL, let accountID, let token = bearerToken else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        _ = try await personalCustodyAccountID()
        let principal: Principal = try await custodyRequest("api/v1/auth/session", limit: 8192)
        guard principal.admitted else { throw PersonalCustodyHandoffError.contextChanged }
        let account: Account = try await custodyRequest("api/v1/account", limit: 64 * 1024)
        guard baseURL == origin, self.accountID == accountID, bearerToken == token, account.id == accountID else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        return PersonalCustodyContext(origin: origin, accountID: accountID, memberID: principal.memberID,
            name: account.name, sessionIdentity: personalCustodySessionIdentity)
    }

    func importedOutletConversations(after: String? = nil) async throws -> ImportedOutletConversationPage {
        guard after.map(ImportedOutletConversationPage.validContinuation) ?? true else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let result: ImportedOutletConversationPage = try await custodyRequest("api/v1/private-chat-histories/available",
            query: after.map { [URLQueryItem(name: "after", value: $0)] } ?? [], limit: 128 * 1024)
        try result.validate(after: after)
        return result
    }

    func authorizePersonalCustody(_ review: PersonalCustodyReview) async throws -> PersonalCustodyGrant {
        struct Input<Source: Encodable>: Encodable {
            let personalAccountID: String
            let personalMemberID: String
            let source: Source
            enum CodingKeys: String, CodingKey {
                case personalAccountID = "personal_account_id", personalMemberID = "personal_member_id", source
            }
        }
        try requireCustodyContext(review.outlet)
        let owner = review.destination
        switch review.source {
        case let .conversation(source):
            return try await custodyRequest("api/v1/private-chat-histories/authorize-claim",
                body: encoder.encode(Input(personalAccountID: owner.accountID, personalMemberID: owner.memberID, source: source)),
                limit: 8192)
        case let .contribution(source):
            return try await custodyRequest("api/v1/private-chat-histories/authorize-authored-copy",
                body: encoder.encode(Input(personalAccountID: owner.accountID, personalMemberID: owner.memberID, source: source)),
                limit: 8192)
        }
    }

    func claimOutletConversation(_ grant: PersonalCustodyGrant, review: PersonalCustodyReview) async throws -> Chat {
        try requireCustodyContext(review.destination)
        try grant.check(review)
        guard case .conversation = review.source else { throw PersonalCustodyHandoffError.invalidSelection }
        let result: Chat = try await custodyRequest("api/v1/private-chat-histories/claim",
            body: encoder.encode(grant.request), timeout: 1860, limit: 64 * 1024)
        return try checkedCustodyChat(result, resultID: grant.resultID, owner: review.destination)
    }

    func readClaimedConversation(_ id: String, owner: PersonalCustodyContext) async throws -> Chat {
        try requireCustodyContext(owner)
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let result: Chat = try await custodyRequest("api/v1/chats/\(Self.pathSegment(id))", limit: 1_048_576)
        return try checkedCustodyChat(result, resultID: id, owner: owner)
    }

    private func checkedCustodyChat(_ chat: Chat, resultID: String, owner: PersonalCustodyContext) throws -> Chat {
        let member = MemberIdentity(accountID: owner.accountID, memberID: owner.memberID)
        guard chat.chatID == resultID, chat.ownerAccountID == owner.accountID,
              chat.form.imported?.owner == member, chat.participants.map(\.member) == [member] else {
            throw BasstokTransportError.invalidResponse
        }
        return chat
    }

    func copyAuthoredContribution(_ grant: PersonalCustodyGrant, review: PersonalCustodyReview) async throws -> AuthoredContributionArchive {
        try requireCustodyContext(review.destination)
        try grant.check(review)
        guard case let .contribution(source) = review.source else { throw PersonalCustodyHandoffError.invalidSelection }
        let result: AuthoredContributionArchive = try await custodyRequest("api/v1/private-chat-histories/copy-authored",
            body: encoder.encode(grant.request), timeout: 1860, limit: 8 * 1024 * 1024)
        let checked = try checkedContribution(result, id: grant.resultID, owner: review.destination)
        guard checked.source == source, checked.authority == MemberIdentity(accountID: review.outlet.accountID,
                memberID: review.outlet.memberID), ReviewedContributionText(body: result.body, title: result.title) == review.text else {
            throw BasstokTransportError.invalidResponse
        }
        return checked
    }

    func authoredContributionArchives(owner: PersonalCustodyContext, after: String? = nil) async throws -> AuthoredContributionArchivePage {
        try requireCustodyContext(owner)
        let result: AuthoredContributionArchivePage = try await custodyRequest("api/v1/authored-contributions",
            query: after.map { [URLQueryItem(name: "after", value: $0)] } ?? [], limit: 16 * 1024)
        guard result.items.count <= 64, result.items.allSatisfy(custodyDigest), Set(result.items).count == result.items.count,
              result.nextAfter.map({ $0 != after && $0.utf8.count <= 4096 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func revokePersonalCustodySession() async throws {
        guard isSavedAccountSession, baseURL?.scheme == "https", bearerToken != nil else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let (_, response) = try await dataRequest("api/v1/auth/session", method: "DELETE",
            headers: ["Cache-Control": "no-store"], timeout: 10, maximumResponseBytes: 8192,
            allowCookies: false, delegate: NoHTTPRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw BasstokTransportError.invalidResponse }
    }

    func reviewedContribution(_ selection: AuthoredContributionSelection,
                              owner: PersonalCustodyContext) async throws -> PersonalCustodyItem {
        try requireCustodyContext(owner)
        guard selection.isValid else { throw PersonalCustodyHandoffError.invalidSelection }
        let path = "api/v1/contents/\(Self.pathSegment(selection.storyID))"
        let story: Story = try await custodyRequest(path, limit: 8 * 1024 * 1024)
        guard story.id == selection.storyID else { throw BasstokTransportError.invalidResponse }
        let body: String
        if let replyID = selection.replyID {
            let reply: Reply = try await custodyRequest("\(path)/comments/\(Self.pathSegment(replyID))", limit: 8 * 1024 * 1024)
            guard reply.id == replyID, reply.authorship.memberID == owner.memberID else {
                throw PersonalCustodyHandoffError.contextChanged
            }
            body = reply.body
        } else {
            guard story.authorship.memberID == owner.memberID else { throw PersonalCustodyHandoffError.contextChanged }
            body = story.body
        }
        return PersonalCustodyItem(contribution: selection, storyTitle: story.title, body: body)
    }

    func readAuthoredContribution(_ id: String, owner: PersonalCustodyContext) async throws -> AuthoredContributionArchive {
        try requireCustodyContext(owner)
        guard custodyDigest(id) else { throw PersonalCustodyHandoffError.invalidSelection }
        let result: AuthoredContributionArchive = try await custodyRequest("api/v1/authored-contributions/\(id)", limit: 8 * 1024 * 1024)
        return try checkedContribution(result, id: id, owner: owner)
    }

    func readContributionAttachment(_ attachment: AuthoredContributionArchive.Attachment, in archive: AuthoredContributionArchive,
                                    owner: PersonalCustodyContext, range: Range<UInt64>) async throws -> Data {
        try requireCustodyContext(owner)
        _ = try checkedContribution(archive, id: archive.id, owner: owner)
        guard archive.attachments.contains(attachment), !range.isEmpty, range.upperBound <= attachment.size,
              range.upperBound - range.lowerBound <= 4 * 1024 * 1024 else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let bounds = "\(range.lowerBound)-\(range.upperBound - 1)"
        let path = "api/v1/authored-contributions/\(archive.id)/attachments/\(attachment.id)"
        let (data, response) = try await dataRequest(path,
            headers: ["Range": "bytes=\(bounds)", "Cache-Control": "no-store"],
            maximumResponseBytes: Int(range.upperBound - range.lowerBound), allowCookies: false, delegate: NoHTTPRedirects())
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.value(forHTTPHeaderField: "Content-Range") == "bytes \(bounds)/\(attachment.size)",
              UInt64(data.count) == range.upperBound - range.lowerBound else { throw BasstokTransportError.invalidResponse }
        return data
    }

    func writeContributionAttachment(_ attachment: AuthoredContributionArchive.Attachment,
                                     in archive: AuthoredContributionArchive, owner: PersonalCustodyContext,
                                     to file: URL, requireCurrent: @Sendable () async throws -> Void) async throws {
        try requireCustodyContext(owner)
        _ = try checkedContribution(archive, id: archive.id, owner: owner)
        guard file.isFileURL, archive.attachments.contains(attachment) else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let path = "api/v1/authored-contributions/\(archive.id)/attachments/\(attachment.id)"
        try await writeCustodyAttachment(path, query: [], size: attachment.size, sha256: attachment.sha256,
                                       to: file, requireCurrent: requireCurrent)
    }

    func writeImportedMessageAttachment(_ asset: Asset, source: MessageAssetSource, owner: PersonalCustodyContext,
                                        to file: URL, requireCurrent: @Sendable () async throws -> Void) async throws {
        try requireCustodyContext(owner)
        guard file.isFileURL, source.chatID.ownerAccountID == owner.accountID,
              UUID(uuidString: asset.id)?.uuidString.lowercased() == asset.id,
              asset.size <= 68_719_476_736, custodyDigest(asset.sha256) else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let query = try assetReadQuery(ownerAccountID: owner.accountID, messageSource: source)
        let path = "api/v1/assets/\(urlPathComponent(asset.id))"
        try await writeCustodyAttachment(path, query: query, size: asset.size, sha256: asset.sha256,
                                       to: file, requireCurrent: requireCurrent)
    }

    func importedMessageAttachment(_ id: String, source: MessageAssetSource,
                                   owner: PersonalCustodyContext) async throws -> Asset {
        try requireCustodyContext(owner)
        guard source.chatID.ownerAccountID == owner.accountID,
              UUID(uuidString: id)?.uuidString.lowercased() == id else {
            throw PersonalCustodyHandoffError.invalidSelection
        }
        let query = try assetReadQuery(ownerAccountID: owner.accountID, messageSource: source) +
            [URLQueryItem(name: "metadata", value: "1")]
        let result: Asset = try await custodyRequest("api/v1/assets/\(urlPathComponent(id))",
                                                     query: query, limit: 512 * 1024)
        guard result.id == id, result.size <= 68_719_476_736, custodyDigest(result.sha256) else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    private func writeCustodyAttachment(_ path: String, query: [URLQueryItem], size: UInt64, sha256: String,
                                       to file: URL, requireCurrent: @Sendable () async throws -> Void) async throws {
        try await requireCurrent()
        var request = try makeRequest(path, method: "GET", query: query, body: nil, contentType: nil, authenticated: true,
            headers: ["Cache-Control": "no-store", "Accept-Encoding": "identity"], timeout: 60,
            accept: "application/octet-stream")
        request.httpShouldHandleCookies = false
        let (bytes, response) = try await session.bytes(for: request, delegate: NoHTTPRedirects())
        let transfer = bytes.task
        defer { transfer.cancel() }
        guard let http = response as? HTTPURLResponse else { throw BasstokTransportError.invalidResponse }
        if http.statusCode != 200 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw BasstokAPIError(status: http.statusCode, code: "request_failed",
                message: localized("The request could not be completed."), retryable: retryAfter != nil, retryAfter: retryAfter)
        }
        guard response.expectedContentLength == Int64(size) else { throw BasstokTransportError.invalidResponse }
        try await requireCurrent()
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try await withTaskCancellationHandler {
            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            var verified = SHA256()
            var count: UInt64 = 0
            for try await byte in bytes {
                try Task.checkCancellation()
                guard count < size else { throw BasstokTransportError.invalidResponse }
                buffer.append(byte)
                count += 1
                if buffer.count == 64 * 1024 {
                    try await requireCurrent()
                    verified.update(data: buffer)
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            verified.update(data: buffer)
            guard count == size,
                  verified.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
                throw BasstokTransportError.invalidResponse
            }
            try handle.write(contentsOf: buffer)
            try await requireCurrent()
        } onCancel: { transfer.cancel() }
    }

    private func checkedContribution(_ result: AuthoredContributionArchive, id: String,
                                     owner: PersonalCustodyContext) throws -> AuthoredContributionArchive {
        guard custodyDigest(id), result.id == id, result.source.isValid,
              result.owner == MemberIdentity(accountID: owner.accountID, memberID: owner.memberID),
              result.authority.accountID != owner.accountID,
              Set(result.attachments.map(\.id)).count == result.attachments.count,
              result.attachments.allSatisfy({ UUID(uuidString: $0.id)?.uuidString.lowercased() == $0.id &&
                  $0.size <= 68_719_476_736 && custodyDigest($0.sha256) }) else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    private func requireCustodyContext(_ context: PersonalCustodyContext) throws {
        guard isSavedAccountSession, bearerToken != nil, baseURL == context.origin, accountID == context.accountID,
              personalCustodySessionIdentity == context.sessionIdentity else {
            throw PersonalCustodyHandoffError.contextChanged
        }
    }

    private func custodyRequest<Response: Decodable>(_ path: String, query: [URLQueryItem] = [], body: Data? = nil,
        authenticated: Bool = true, timeout: TimeInterval = 30, limit: Int) async throws -> Response {
        guard isSavedAccountSession, baseURL?.scheme == "https", !authenticated || bearerToken != nil else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let (data, _) = try await dataRequest(path, method: body == nil ? "GET" : "POST", query: query,
            body: body, contentType: body.map { _ in "application/json" }, authenticated: authenticated,
            headers: ["Cache-Control": "no-store"], timeout: timeout, maximumResponseBytes: limit,
            allowCookies: false, delegate: NoHTTPRedirects())
        return try decoder.decode(Response.self, from: data)
    }

    func passkeyAuthorizationOrigin(rpID: String) async throws -> URL {
        let context = try await authenticationContext()
        let origin = try Self.normalizeCommunityAddress(context.authenticationOrigin, allowLocalHTTP: false)
        try PasskeyEncoding.validateTrust(rpID: rpID, origin: origin)
        if origin != baseURL {
            let canonical: AccountContext = try await get("api/v1/context", authenticated: false, baseURL: origin)
            guard canonical.accountID == context.accountID,
                  canonical.authenticationOrigin == origin.absoluteString else {
                throw BasstokTransportError.invalidResponse
            }
        }
        return origin
    }

    func validateSession() async throws -> Principal {
        try await get("api/v1/auth/session")
    }

    func nativeAppChallenge() async throws -> NativeAppChallenge {
        try await jsonRequest("api/v1/auth/app/challenge", method: "POST", body: ["platform": "apple"])
    }

    func verifyNativeApp(challenge: String, proof: AppleAppProof) async throws -> Principal {
        guard Data(base64Encoded: proof.keyID)?.count == 32, proof.keyID.utf8.count == 44,
              !proof.attestation.isEmpty, proof.attestation.count <= 32_768 else { throw BasstokTransportError.invalidResponse }
        return try await jsonRequest("api/v1/auth/app/verify", method: "POST",
            body: ["platform": "apple", "challenge": challenge, "key_id": proof.keyID,
                   "token": proof.attestation.base64EncodedString()])
    }

    func revokeSession() async throws {
        try await noContent("api/v1/auth/session", method: "DELETE")
    }

    func memberSafety() async throws -> MemberSafety {
        try await get("api/v1/member-access/safety")
    }


    func accountStatistics() async throws -> ChannelStatistics {
        try requireCurrentAuthorizationContext()
        guard !publicReadOnly, let bearerToken, !bearerToken.isEmpty else {
            throw APIAuthorizationContextError.staleOrMissingContext
        }
        let (data, _) = try await dataRequest("api/v1/account/statistics",
            headers: ["Cache-Control": "no-store"], timeout: 15, maximumResponseBytes: 256 * 1024,
            delegate: NoHTTPRedirects())
        do { return try decoder.decode(ChannelStatistics.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func accountUsage() async throws -> AccountUsage {
        let data = try await request("api/v1/account/usage", timeout: 15)
        guard data.count <= 8_192 else { throw BasstokTransportError.invalidResponse }
        do { return try decoder.decode(AccountUsage.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func accountPlan() async throws -> AccountPlan {
        try await get("api/v1/account/plan")
    }

    func verifyApplePlan(originalTransactionID: String? = nil) async throws -> AccountPlan {
        if let originalTransactionID, !AccountPlan.validTransactionID(originalTransactionID) {
            throw BasstokTransportError.invalidResponse
        }
        let body = originalTransactionID.map { ["original_transaction_id": $0] } ?? [:]
        return try await jsonRequest("api/v1/account/plan/apple", method: "POST", body: body)
    }

    func refreshGooglePlan() async throws -> AccountPlan {
        try await jsonRequest("api/v1/account/plan/google", method: "POST", body: [String: String]())
    }

    func callingCredit(transactionID: String? = nil) async throws -> CallingCredit {
        if let transactionID {
            guard AccountPlan.validTransactionID(transactionID) else { throw BasstokTransportError.invalidResponse }
            let result: CallingCredit = try await jsonRequest("api/v1/account/calling-credit/apple", method: "POST",
                                                              body: ["transaction_id": transactionID])
            guard result.purchaseStatus != nil else { throw BasstokTransportError.invalidResponse }
            return result
        }
        let result: CallingCredit = try await get("api/v1/account/calling-credit")
        guard result.purchaseStatus == nil else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func memberContacts() async throws -> MemberContacts {
        let book: MemberContacts = try await get("api/v1/member-access/contacts")
        guard book.isValid else { throw BasstokTransportError.invalidResponse }
        return book
    }

    func privateContactLists(cursor: String? = nil) async throws -> PrivateContactListPage {
        guard cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw BasstokTransportError.invalidResponse }
        let page: PrivateContactListPage = try await get("api/v1/member-access/contact-lists",
            query: cursor.map { [.init(name: "cursor", value: $0)] } ?? [])
        guard page.nextCursor == nil || page.nextCursor != cursor else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func savePrivateContactList(name: String, revision: UInt64, id: String? = nil) async throws -> PrivateContactListResult {
        guard PrivateContactList.validName(name), id.map(PrivateContactList.validID) ?? true, revision < UInt64.max else {
            throw BasstokTransportError.invalidResponse
        }
        struct Body: Encodable { let expected_revision: UInt64; let name: String }
        let result: PrivateContactListResult = try await jsonRequest("api/v1/member-access/contact-lists" + (id.map { "/" + $0 } ?? ""),
            method: id == nil ? "POST" : "PUT", body: Body(expected_revision: revision, name: name))
        guard result.revision == revision + 1, result.list.isValid, result.list.name == name,
              id == nil || result.list.id == id else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func deletePrivateContactList(id: String, revision: UInt64) async throws {
        guard PrivateContactList.validID(id), revision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable { let expected_revision: UInt64 }
        let (data, response) = try await dataRequest("api/v1/member-access/contact-lists/" + id, method: "DELETE",
            body: try encoder.encode(Body(expected_revision: revision)), contentType: "application/json")
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else { throw BasstokTransportError.invalidResponse }
    }

    func setPrivateContactListMembership(id: String, target: ContactTarget, included: Bool, revision: UInt64) async throws -> PrivateContactListResult {
        guard PrivateContactList.validID(id), target.isValid, revision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable { let expected_revision: UInt64; let target: ContactTarget; let included: Bool }
        let result: PrivateContactListResult = try await jsonRequest("api/v1/member-access/contact-lists/" + id + "/membership", method: "PUT",
            body: Body(expected_revision: revision, target: target, included: included))
        guard result.revision == revision + 1, result.list.isValid, result.list.id == id else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func contactDirectory(expectedOwner: MemberIdentity, query: String = "", cursor: String? = nil, hidden: Bool = false, limit: Int = 50, view: ContactDirectoryView = .contacts, sort: ContactDirectorySort = .recent, list: ContactDirectoryList = .all, customList: String? = nil, exactPhone: Bool = false) async throws -> ContactDirectoryPage {
        guard expectedOwner.accountID == accountID, !hidden || view == .contacts,
              !exactPhone || (view == .recipients && !hidden && list == .all && customList == nil && PhoneCall.validNumber(query)),
              list == .all || (!hidden && view == .contacts),
              customList.map({ PrivateContactList.validID($0) && list == .all && !hidden && view == .contacts }) ?? true,
              query.utf8.count <= 256, (1...100).contains(limit),
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else { throw BasstokTransportError.invalidResponse }
        var parameters = [URLQueryItem(name: "hidden", value: hidden ? "true" : "false"), .init(name: "limit", value: String(limit)), .init(name: "view", value: view.rawValue), .init(name: "sort", value: sort.rawValue), .init(name: "list", value: list.rawValue)]
        if !query.isEmpty { parameters.append(.init(name: "query", value: query)) }
        if let cursor { parameters.append(.init(name: "cursor", value: cursor)) }
        if let customList { parameters.append(.init(name: "custom_list", value: customList)) }
        let data = try await request("api/v1/member-access/contact-directory", query: parameters,
            headers: exactPhone && cursor == nil ? ["Prefer": "exact-phone"] : [:])
        do {
            let page = try decoder.decode(ContactDirectoryPage.self, from: data)
            guard page.items.count <= limit, page.nextCursor == nil || page.nextCursor != cursor,
                  page.items.allSatisfy({ entry in
                      if let reference = entry.name.source.savedReference, reference.owner != expectedOwner { return false }
                      if case .savedContact(let reference) = entry.target { return view == .contacts && reference.owner == expectedOwner && (entry.latest?.source.belongs(to: expectedOwner) ?? true) }
                      return entry.latest?.source.belongs(to: expectedOwner) ?? true
                  }),
                  !hidden || page.items.allSatisfy({ $0.actions.isEmpty && $0.chat == nil }) else {
                throw BasstokTransportError.invalidResponse
            }
            return page
        } catch { throw BasstokTransportError.invalidResponse }
    }

    func contactActivity(expectedOwner: MemberIdentity, target: ContactTarget, cursor: String? = nil,
                         source: ContactActivitySource? = nil) async throws -> ContactActivityPage {
        guard expectedOwner.accountID == accountID, target.isValid, cursor == nil || source == nil,
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true,
              source?.belongs(to: expectedOwner) ?? true else { throw BasstokTransportError.invalidResponse }
        if case .savedContact(let saved) = target, saved.owner != expectedOwner { throw BasstokTransportError.invalidResponse }
        var parameters = [URLQueryItem(name: "target", value: String(decoding: try encoder.encode(target), as: UTF8.self))]
        if let cursor { parameters.append(.init(name: "cursor", value: cursor)) }
        if let source { parameters.append(.init(name: "source", value: String(decoding: try encoder.encode(source), as: UTF8.self))) }
        let data = try await request("api/v1/member-access/contact-activity", query: parameters)
        let page = try decoder.decode(ContactActivityPage.self, from: data)
        guard page.nextCursor == nil || page.nextCursor != cursor,
              page.items.allSatisfy({ item in
                  guard item.source.belongs(to: expectedOwner) else { return false }
                  if case .phoneSelection(let reference, _) = item.source { return target == .savedContact(reference) }
                  return true
              }),
              source == nil || (page.nextCursor == nil && page.items.count == 1 && page.items[0].source == source) else { throw BasstokTransportError.invalidResponse }
        return page
    }


    func contactDraftOpen(expectedOwner: MemberIdentity, target: ContactTarget, activity: ContactActivity) async throws -> ContactDraftOpen {
        guard expectedOwner.accountID == accountID, target.isValid, activity.isValid, case .emailDraft(let source, let revision) = activity.source,
              activity.source.belongs(to: expectedOwner), let disposition = activity.draft else { throw BasstokTransportError.invalidResponse }
        if case .savedContact(let reference) = target, reference.owner != expectedOwner { throw BasstokTransportError.invalidResponse }
        let mailbox = try await mailbox(owner: expectedOwner)
        guard mailbox.locator == source.mailbox else { throw BasstokTransportError.invalidResponse }
        let value = try await mailboxEmail(disposition.result ?? source, mailbox: mailbox)
        switch disposition {
        case .editing, .frozen:
            guard let draft = value.email.savedDraft, draft.revision == revision,
                  (disposition == .editing ? draft.stage == .editing : [.submitting, .scheduled].contains(draft.stage)) else {
                throw BasstokTransportError.invalidResponse
            }
        case .failed, .unconfirmed:
            guard let result = value.email.outgoing, result.author == expectedOwner,
                  (disposition == .failed(value.email.locator(in: mailbox)) ? result.status == .failed : result.status == .unconfirmed) else {
                throw BasstokTransportError.invalidResponse
            }
        }
        // The exact current source must still match this contact after Mailbox I/O.
        let current = try await contactActivity(expectedOwner: expectedOwner, target: target, source: activity.source)
        guard current.items.first == activity else { throw BasstokTransportError.invalidResponse }
        try Task.checkCancellation()
        return .init(mailbox: mailbox, email: value.email)
    }

    func setContactHidden(_ hidden: Bool, target: ContactTarget) async throws {
        guard target.isValid else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable { let target: ContactTarget; let hidden: Bool }
        let (data, response) = try await dataRequest("api/v1/member-access/contact-visibility", method: "PUT",
            body: try encoder.encode(Body(target: target, hidden: hidden)), contentType: "application/json")
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else { throw BasstokTransportError.invalidResponse }
    }

    func contactName(number: String, selection: ContactNameSelection) async throws -> PrivateContactName {
        guard PhoneCall.validNumber(number) else { throw BasstokTransportError.invalidResponse }
        var query = [URLQueryItem(name: "number", value: number), .init(name: "query", value: selection.query),
            .init(name: "hidden", value: selection.hidden ? "true" : "false"), .init(name: "limit", value: String(selection.limit)), .init(name: "view", value: selection.view.rawValue), .init(name: "sort", value: selection.sort.rawValue), .init(name: "list", value: selection.list.rawValue)]
        if let list = selection.customList { query.append(.init(name: "custom_list", value: list)) }
        if let cursor = selection.cursor { query.append(.init(name: "cursor", value: cursor)) }
        let (data, response) = try await dataRequest("api/v1/member-access/contact-name", query: query, maximumResponseBytes: 8192)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(PrivateContactName.self, from: data)
        guard result.isValid, result.number == number else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func saveContactName(_ name: String, number: String, revision: UInt64, selection: ContactNameSelection) async throws -> PrivateContactName {
        guard PhoneCall.validNumber(number), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 512, !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              revision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable {
            let number: String
            let name: String
            let expected_revision: UInt64
            let selection: ContactNameSelection
        }
        let (data, response) = try await dataRequest("api/v1/member-access/contact-name", method: "PUT",
            body: try encoder.encode(Body(number: number, name: name, expected_revision: revision, selection: selection)),
            contentType: "application/json", maximumResponseBytes: 8192)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(PrivateContactName.self, from: data)
        guard result.isValid, result.number == number, result.name == name, result.revision == revision + 1 else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func savePrivateContact(_ details: SavedContactDetails, revision: UInt64, id: String? = nil,
                            source: SavedContactSource? = nil, selection: SavedContactSelection? = nil,
                            purpose: SavedContactCapturePurpose? = nil) async throws -> SavedPrivateContactResult {
        try details.validate()
        guard source == nil || (source?.isValid == true && id == nil) else { throw BasstokTransportError.invalidResponse }
        guard selection.map({ $0.isPresent(in: details) && (source == nil || purpose != nil) && id == nil }) ?? true,
              purpose.map({ $0.isValid && selection?.kind == .phone && id == nil }) ?? true else { throw BasstokTransportError.invalidResponse }
        guard revision < UInt64.max, id.map({ $0.utf8.count == 32 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        struct Body: Encodable {
            let expected_revision: UInt64; let details: SavedContactDetails; let source: SavedContactSource?
            let selection: SavedContactSelection?; let purpose: SavedContactCapturePurpose?
        }
        let path = "api/v1/member-access/saved-contacts" + (id.map { "/" + $0 } ?? "")
        let (data, response) = try await dataRequest(path, method: id == nil ? "POST" : "PUT",
            body: try encoder.encode(Body(expected_revision: revision, details: details, source: source, selection: selection, purpose: purpose)),
            contentType: "application/json", maximumResponseBytes: 128 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == (id == nil ? 201 : 200) else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(SavedPrivateContactResult.self, from: data)
        guard result.contact.isValid, (purpose == nil ? result.revision == revision + 1 : result.revision > revision),
              id.map({ $0 == result.contact.id }) ?? (purpose != nil || (selection.map { $0.isPresent(in: result.contact.details) } ??
                (source == nil ? result.contact.details == details : result.contact.effectiveSource == source)))
        else { throw BasstokTransportError.invalidResponse }
        if let purpose {
            guard result.contact.lastPhoneSelection?.requestID == purpose.requestID,
                  result.contact.lastPhoneSelection?.phone == selection?.value else { throw BasstokTransportError.invalidResponse }
        }
        return result
    }

    // Explicit replacement, never picker enrichment.
    func replacePrivateContact(_ contact: SavedPrivateContact, details: SavedContactDetails,
                               revision: UInt64) async throws -> SavedPrivateContactResult {
        try details.validate()
        guard contact.isValid, details.photo == contact.details.photo, revision < UInt64.max else {
            throw BasstokTransportError.invalidResponse
        }
        struct Body: Encodable { let expected_revision: UInt64; let details: SavedContactDetails }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts/" + contact.id, method: "PATCH",
            body: try encoder.encode(Body(expected_revision: revision, details: details)),
            contentType: "application/json", maximumResponseBytes: 128 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(SavedPrivateContactResult.self, from: data)
        guard result.revision == revision + 1, result.contact.isValid, result.contact.id == contact.id,
              result.contact.source == contact.source, result.contact.selectionSource == contact.selectionSource,
              result.contact.lastPhoneSelection == contact.lastPhoneSelection,
              result.contact.details == details else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func deletePrivateContact(id: String, revision: UInt64) async throws {
        guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              revision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable { let expected_revision: UInt64 }
        let (_, response) = try await dataRequest("api/v1/member-access/saved-contacts/" + id, method: "DELETE",
            body: try encoder.encode(Body(expected_revision: revision)), contentType: "application/json", maximumResponseBytes: 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw BasstokTransportError.invalidResponse }
    }

    func savedContactEmailPhotos(_ addresses: [String], owner: MemberIdentity) async throws -> SavedContactEmailPhotos {
        guard owner.accountID == accountID, (1...20).contains(addresses.count),
              Set(addresses).count == addresses.count,
              addresses.allSatisfy({ canonicalEmailPhotoAddress($0) == $0 }) else { throw BasstokTransportError.invalidResponse }
        struct Body: Encodable { let addresses: [String] }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts/email-photos", method: "POST",
            body: try encoder.encode(Body(addresses: addresses)), contentType: "application/json", maximumResponseBytes: 16 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let value = try decoder.decode(SavedContactEmailPhotos.self, from: data)
        guard value.owner == owner, value.items.count <= addresses.count,
              Set(value.items.map(\.address)).count == value.items.count,
              value.items.allSatisfy({ addresses.contains($0.address) && $0.reference(owner: owner).isValid && UUID(uuidString: $0.assetID) != nil }) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func savedPrivateContact(id: String) async throws -> SavedPrivateContactResult {
        guard id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw BasstokTransportError.invalidResponse
        }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts/" + id, maximumResponseBytes: 128 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(SavedPrivateContactResult.self, from: data)
        guard result.contact.isValid, result.contact.id == id else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func savedPrivateContacts(source: SavedContactSource? = nil, cursor: String? = nil, selectionRequestID: String? = nil) async throws -> SavedPrivateContactPage {
        guard source?.isValid ?? true, source == nil || cursor == nil,
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true,
              selectionRequestID.map({ SavedContactCapturePurpose(type: .phoneSelection, requestID: $0).isValid && source == nil && cursor == nil }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        var query: [URLQueryItem] = []
        if let source { query = [.init(name: "source_id", value: source.sourceID), .init(name: "record_id", value: source.recordID)] }
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        if let selectionRequestID { query.append(.init(name: "selection_request_id", value: selectionRequestID)) }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts", query: query, maximumResponseBytes: 1024 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let page = try decoder.decode(SavedPrivateContactPage.self, from: data)
        if let source {
            guard page.nextCursor == nil, page.items.count <= 1, page.items.allSatisfy({ $0.effectiveSource == source }) else {
                throw BasstokTransportError.invalidResponse
            }
        }
        if let selectionRequestID {
            guard page.nextCursor == nil, page.items.count <= 1,
                  page.items.allSatisfy({ $0.lastPhoneSelection?.requestID == selectionRequestID }) else { throw BasstokTransportError.invalidResponse }
        }
        return page
    }

    func adoptPrivateContact(_ reference: SavedContactReference, source: SavedContactSource,
                             details: SavedContactDetails, revision: UInt64) async throws -> SavedPrivateContactResult {
        guard reference.isValid, source.isValid, revision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        try details.validate()
        struct Body: Encodable { let expected_revision: UInt64; let source: SavedContactSource; let details: SavedContactDetails }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts/" + reference.contactID + "/adopt-source", method: "POST",
            body: try encoder.encode(Body(expected_revision: revision, source: source, details: details)),
            contentType: "application/json", maximumResponseBytes: 128 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let result = try decoder.decode(SavedPrivateContactResult.self, from: data)
        guard result.revision == revision + 1, result.contact.isValid, result.contact.id == reference.contactID,
              result.contact.effectiveSource == source else { throw BasstokTransportError.invalidResponse }
        return result
    }


    func savedPrivateContacts(callID: String, cursor: String? = nil, limit: Int = 20) async throws -> SavedPrivateContactPage {
        guard callID.utf8.count == 64, callID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (1...20).contains(limit), cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        var query: [URLQueryItem] = [.init(name: "call_id", value: callID), .init(name: "limit", value: String(limit))]
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let (data, response) = try await dataRequest("api/v1/member-access/saved-contacts", query: query,
            maximumResponseBytes: 1024 * 1024)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BasstokTransportError.invalidResponse }
        let page = try decoder.decode(SavedPrivateContactPage.self, from: data)
        guard page.items.count <= limit else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func uploadPrivateContactPhoto(_ image: PickedContactImage, contactID: String, memberID: String) async throws -> Asset {
        guard image.data.count > 0, image.data.count <= 8 * 1024 * 1024,
              image.mediaType.hasPrefix("image/"), ActivityPush.validReference(memberID),
              contactID.utf8.count == 32, contactID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw BasstokTransportError.invalidResponse
        }
        let data = try await request("api/v1/assets", method: "POST", query: [
            .init(name: "member_id", value: memberID), .init(name: "saved_contact_id", value: contactID),
            .init(name: "name", value: "Contact photo"), .init(name: "media_type", value: image.mediaType)
        ], body: image.data, contentType: image.mediaType, headers: ["Idempotency-Key": StableIdentity.uuid()], timeout: 120)
        let asset = try decoder.decode(Asset.self, from: data)
        guard UUID(uuidString: asset.id) != nil, asset.memberImage == .privateContact(contactID),
              asset.mediaType == image.mediaType, asset.size == UInt64(image.data.count) else { throw BasstokTransportError.invalidResponse }
        return asset
    }

    func setContactSource(_ sourceID: String, revision: UInt64, contacts: [AccountContact]?) async throws -> MemberContacts {
        struct Replacement: Encodable {
            let expected_revision: UInt64
            let contacts: [AccountContact]
        }
        let path = "api/v1/member-access/contact-sources/\(urlPathComponent(sourceID))"
        if let contacts {
            return try await jsonRequest(path, method: "PUT", body: Replacement(expected_revision: revision, contacts: contacts))
        }
        return try await jsonRequest(path, method: "DELETE", body: ["expected_revision": revision])
    }

    func accountPhone(_ action: MemberPhoneAction = .load) async throws -> MemberPhone {
        switch action {
        case .load:
            return try await get("api/v1/member-access/phone")
        case .request(let number, let channel, let voiceCallerIDConsent):
            guard MemberPhone.validNumber(number) else { throw BasstokTransportError.invalidResponse }
            guard !voiceCallerIDConsent || channel == .sms else { throw BasstokTransportError.invalidResponse }
            guard let binding = bearerToken else { throw BasstokTransportError.invalidResponse }
            struct Body: Encodable {
                let phone_number: String
                let channel: String
                let voice_caller_id_consent: Bool
                let device_proof: PhoneDeviceProof
            }
            let proof = try await phoneDeviceProof(path: "/api/v1/member-access/phone/verification",
                number: number, channel: channel.rawValue, binding: binding, voiceCallerIDConsent: voiceCallerIDConsent)
            return try await jsonRequest("api/v1/member-access/phone/verification", method: "POST",
                body: Body(phone_number: number, channel: channel.rawValue,
                    voice_caller_id_consent: voiceCallerIDConsent, device_proof: proof))
        case .complete(let verificationID, let code):
            guard !verificationID.isEmpty, MemberPhone.validCode(code) else { throw BasstokTransportError.invalidResponse }
            return try await jsonRequest("api/v1/member-access/phone/verification/complete", method: "POST",
                                         body: ["verification_id": verificationID, "code": code])
        case .remove:
            let data = try await request("api/v1/member-access/phone", method: "DELETE")
            return try decoder.decode(MemberPhone.self, from: data)
        }
    }

    func officialApps() async throws -> ManagedAppCatalog {
        try await get("api/v1/apps")
    }

    func setOfficialApp(_ app: ManagedApp, enabled: Bool, welcomeMessage: String? = nil) async throws {
        try await jsonNoContent(
            "api/v1/apps/\(urlPathComponent(app.id))", method: "PUT",
            body: ManagedAppMutation(enabled: enabled, scope: app.scope,
                                       contentLabelID: app.contentLabelID,
                                       welcomeMessage: welcomeMessage)
        )
    }

    func acceptTerms(version: String) async throws {
        try await jsonNoContent(
            "api/v1/member-access/terms", method: "PUT",
            body: TermsAcceptanceMutation(version: version)
        )
    }

    func updateAccountName(_ displayName: String) async throws {
        try await jsonNoContent(
            "api/v1/member-access/name", method: "PUT", body: ["display_name": displayName]
        )
    }

    func memberPrivacy() async throws -> MemberPrivacy {
        try await get("api/v1/member-access/privacy")
    }

    func memberLastActivity(_ memberID: String) async throws -> MemberLastActivity {
        try await get("api/v1/members/\(urlPathComponent(memberID))/last-activity")
    }

    func setMemberPrivacy(_ privacy: MemberPrivacy) async throws {
        try await jsonNoContent("api/v1/member-access/privacy", method: "PUT", body: privacy)
    }

    func setProfilePhoto(_ data: Data?, memberID: String) async throws {
        var reference: CanonicalReference?
        if let data {
            guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
            let payload = try await request("api/v1/assets", method: "POST", query: [
                URLQueryItem(name: "member_id", value: memberID),
                URLQueryItem(name: "name", value: "Profile.jpg"),
                URLQueryItem(name: "media_type", value: "image/jpeg")
            ], body: data, contentType: "image/jpeg", headers: ["Idempotency-Key": StableIdentity.uuid()], timeout: 120)
            let asset = try decoder.decode(Asset.self, from: payload)
            guard ActivityPush.validReference(asset.id), asset.mediaType == "image/jpeg", asset.size == UInt64(data.count)
            else { throw BasstokTransportError.invalidResponse }
            reference = CanonicalReference(id: asset.id)
        }
        try await jsonNoContent("api/v1/member-access/avatar", method: "PUT", body: MemberAvatarMutation(avatar: reference))
    }

    func markChatRead(chatID: ChatLocator, messageID: String) async throws {
        try await jsonNoContent("api/v1/chats/\(Self.pathSegment(chatID.chatID))/read-receipt", method: "PUT", query: ownerQuery(chatID),
            body: ["through_message_id": messageID])
    }

    func chatReadReceipts(chatID: ChatLocator) async throws -> ChatReadReceipts {
        let result: ChatReadReceipts = try await get("api/v1/chats/\(Self.pathSegment(chatID.chatID))/read-receipts", query: ownerQuery(chatID))
        guard result.items.count <= 256, Set(result.items.map(\.member)).count == result.items.count,
              result.items.allSatisfy({ ActivityPush.validReference($0.throughMessageID) })
        else { throw BasstokTransportError.invalidResponse }
        return result
    }


    func chatNotificationPreference(chatID: ChatLocator, muted: Bool? = nil) async throws -> ChatNotificationPreference {
        let captured = try capturedSession()
        let body = try muted.map { try encoder.encode(ChatNotificationPreference(muted: $0)) }
        let data = try await captured.request("api/v1/chats/\(Self.pathSegment(chatID.chatID))/notification-preference",
            method: muted == nil ? "GET" : "PUT", query: ownerQuery(chatID), body: body,
            contentType: muted == nil ? nil : "application/json")
        return try decoder.decode(ChatNotificationPreference.self, from: data)
    }

    func blockMember(id: MemberIdentity, blocked: Bool) async throws {
        try await noContent(
            "api/v1/member-access/blocked-members/\(urlPathComponent(id.memberID))",
            method: blocked ? "PUT" : "DELETE", query: [URLQueryItem(name: "peer_account_id", value: id.accountID)]
        )
    }

    func report(
        _ subject: SafetyReportSubject, reason: SafetyReportReason, details: String?
    ) async throws {
        try await jsonNoContent(
            "api/v1/safety-reports", method: "POST",
            body: SafetyReportMutation(
                id: StableIdentity.uuid(), subjectKind: subject.kind,
                subjectID: subject.subjectID, parentID: subject.parentID, reason: reason,
                details: details, chatOwnerAccountID: subject.personalChatLocator?.ownerAccountID
            )
        )
    }

    func requestAccountDeletion() async throws {
        try await noContent("api/v1/member-access/deletion", method: "DELETE")
    }


    func openSafetyReports(offset: UInt64) async throws -> ResourcePage<SafetyReport> {
        let page: ResourcePage<SafetyReport> = try await get("api/v1/safety-reports",
            query: pageQuery(offset: offset, limit: 30))
        guard page.items.count <= 30, Set(page.items.map(\.id)).count == page.items.count,
              page.nextOffset.map({ $0 > offset }) ?? true else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func resolveSafetyReport(_ id: String, resolution: String?) async throws {
        struct Resolution: Encodable { let resolution: String? }
        try await jsonNoContent("api/v1/safety-reports/\(urlPathComponent(id))/resolution",
            method: "PUT", body: Resolution(resolution: resolution))
    }

    func member(id: String) async throws -> Member {
        try await get("api/v1/members/\(urlPathComponent(id))")
    }

    func memberPosts(id: String, offset: UInt64 = 0) async throws -> ResourcePage<StorySummary> {
        let page: ResourcePage<StorySummary> = try await get("api/v1/members/\(urlPathComponent(id))/posts", query: pageQuery(offset: offset, limit: 20))
        guard page.items.count <= 20 else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func memberComments(id: String, offset: UInt64 = 0) async throws -> ResourcePage<AuthoredReply> {
        let page: ResourcePage<AuthoredReply> = try await get("api/v1/members/\(urlPathComponent(id))/comments", query: pageQuery(offset: offset, limit: 20))
        guard page.items.count <= 20 else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func searchMembers(
        _ queryText: String,
        offset: UInt64 = 0,
        limit: Int = 20
    ) async throws -> ResourcePage<Participant> {
        let trimmedQuery = trimmedMemberSearchQuery(queryText)
        guard !trimmedQuery.isEmpty,
              trimmedQuery.utf8.count <= maximumMemberSearchQueryBytes,
              (1 ... 50).contains(limit)
        else { throw BasstokTransportError.invalidMemberSearchQuery }
        let queryText = String(trimmedQuery)
        var query = pageQuery(offset: offset, limit: limit)
        query.append(URLQueryItem(name: "q", value: queryText))
        let page: ResourcePage<Participant> = try await get(
            "api/v1/members/search", query: query
        )
        guard page.items.count <= limit else {
            throw BasstokTransportError.invalidResponse
        }
        if let nextOffset = page.nextOffset, nextOffset <= offset {
            throw BasstokTransportError.invalidResponse
        }
        guard page.items.allSatisfy(Self.validMemberSearchParticipant) else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    private static func validMemberSearchParticipant(_ participant: Participant) -> Bool {
        let id = participant.id
        guard !id.isEmpty, id != "index", id.utf8.count <= 128,
              id.utf8.allSatisfy({ byte in
                  byte >= 0x30 && byte <= 0x39 ||
                      byte >= 0x41 && byte <= 0x5a ||
                      byte >= 0x61 && byte <= 0x7a ||
                      byte == 0x2d || byte == 0x2e || byte == 0x5f
              }),
              participant.displayName.utf8.count <= 256,
              participant.displayName.utf8.contains(where: { byte in
                  byte != 0x09 && byte != 0x0a && byte != 0x0b &&
                      byte != 0x0c && byte != 0x0d && byte != 0x20
              })
        else { return false }
        return true
    }

    func memberConnections(cursor: String? = nil, limit: Int = 100) async throws -> MemberConnectionPage {
        guard (1...100).contains(limit), cursor == nil || cursor?.isEmpty == false else {
            throw BasstokTransportError.invalidResponse
        }
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let bytes = try await request("api/v1/member-connections", query: query, maximumResponseBytes: 512 * 1024)
        let page = try decoder.decode(MemberConnectionPage.self, from: bytes)
        guard page.items.count <= limit,
              page.nextCursor == nil || (page.nextCursor?.isEmpty == false && page.nextCursor != cursor) else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    func memberConnection(with memberID: MemberIdentity) async throws -> MemberConnection? {
        do {
            let connection: MemberConnection = try await get(
                "api/v1/member-connections/\(urlPathComponent(memberID.memberID))", query: [URLQueryItem(name: "peer_account_id", value: memberID.accountID)]
            )
            return connection
        } catch let error as BasstokAPIError where error.status == 404 {
            return nil
        }
    }

    func requestMemberConnection(memberID: MemberIdentity) async throws -> MemberConnection {
        let response = try await request(
            "api/v1/member-connections/\(urlPathComponent(memberID.memberID))",
            method: "PUT", query: [URLQueryItem(name: "peer_account_id", value: memberID.accountID)]
        )
        return try decoder.decode(MemberConnection.self, from: response)
    }

    func acceptMemberConnection(memberID: MemberIdentity) async throws -> MemberConnection {
        let response = try await request(
            "api/v1/member-connections/\(urlPathComponent(memberID.memberID))/accept",
            method: "PUT", query: [URLQueryItem(name: "peer_account_id", value: memberID.accountID)]
        )
        return try decoder.decode(MemberConnection.self, from: response)
    }

    func removeMemberConnection(memberID: MemberIdentity) async throws {
        try await noContent(
            "api/v1/member-connections/\(urlPathComponent(memberID.memberID))",
            method: "DELETE", query: [URLQueryItem(name: "peer_account_id", value: memberID.accountID)]
        )
    }

    func labels(
        offset: UInt64 = 0,
        limit: Int = 50
    ) async throws -> ResourcePage<Label> {
        try await get("api/v1/labels", query: pageQuery(offset: offset, limit: limit))
    }

    func topicDetail(id: String) async throws -> TopicDetail {
        let detail: TopicDetail = try await get("api/v1/labels/\(urlPathComponent(id))")
        guard detail.id == id,
              detail.overview.map({ !$0.body.isEmpty && $0.body.utf8.count <= 16384 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        return detail
    }

    func contents(
        labelID: String? = nil,
        offset: UInt64 = 0,
        limit: Int = 30,
        newestFirst: Bool = true,
        featuredOnly: Bool = false
    ) async throws -> ResourcePage<StorySummary> {
        var query = pageQuery(offset: offset, limit: limit)
        if let labelID { query.append(URLQueryItem(name: "label_id", value: labelID)) }
        query.append(URLQueryItem(name: "order", value: newestFirst ? "newest" : "oldest"))
        if featuredOnly { query.append(.init(name: "featured", value: "true")) }
        return try await get("api/v1/contents", query: query)
    }


    func officialPostsFollow() async throws -> OfficialPostsFollow {
        let value: OfficialPostsFollow = try await get("api/v1/member-access/posts/official")
        guard value.owner.accountID == accountID, ActivityPush.validReference(value.owner.memberID) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func setOfficialPostsFollow(_ following: Bool) async throws -> OfficialPostsFollow {
        let value: OfficialPostsFollow = try await jsonRequest("api/v1/member-access/posts/official",
            method: "PUT", body: ["following": following])
        guard value.owner.accountID == accountID, ActivityPush.validReference(value.owner.memberID) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func today(offset: UInt64 = 0, limit: Int = 20) async throws -> TodayPage {
        guard (1...50).contains(limit) else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/member-access/posts", query: [
            .init(name: "section", value: "native"), .init(name: "offset", value: String(offset)),
            .init(name: "limit", value: String(limit))], timeout: 30)
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let page = try decoder.decode(TodayPage.self, from: data)
        guard page.owner.accountID == accountID, ActivityPush.validReference(page.owner.memberID),
              page.channel.accountID == accountID,
              !page.channel.name.isEmpty, page.channel.name.utf8.count <= 256,
              page.channel.picture == nil || UUID(uuidString: page.channel.picture!.id)?.uuidString.lowercased() == page.channel.picture!.id,
              page.items.count <= limit, page.nextOffset == nil || page.nextOffset! > offset,
              Set(page.items.map(\.id)).count == page.items.count else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func collectedSourcePosts(section: SourcePostsSection, link: LinkedWebsite? = nil,
                              cursor: String? = nil, limit: Int = 20, previewThreads: [WebsiteThreadPreviewTarget] = []) async throws -> CollectedSourcePostsPage {
        guard LinkedWebsiteAvailability.enabled else { throw CancellationError() }
        guard (1...50).contains(limit), MessagesEntryPage.validCursor(cursor), section == .participation || link != nil,
              previewThreads.count <= 12, previewThreads.isEmpty || section != .participation,
              previewThreads.allSatisfy({ if case .thread = $0 { return true }; return false }) else {
            throw BasstokTransportError.invalidResponse
        }
        var query = [URLQueryItem(name: "section", value: section.rawValue),
                     .init(name: "limit", value: String(limit))]
        if let link { query += [.init(name: "link_id", value: link.id), .init(name: "generation", value: link.generation)] }
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        if !previewThreads.isEmpty {
            let selection = try JSONEncoder().encode(previewThreads)
            guard let encoded = String(data: selection, encoding: .utf8) else { throw BasstokTransportError.invalidResponse }
            query.append(.init(name: "preview_threads", value: encoded))
        }
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/member-access/posts", query: query, timeout: 30)
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let page = try decoder.decode(CollectedSourcePostsPage.self, from: data)
        guard page.owner.accountID == accountID, ActivityPush.validReference(page.owner.memberID), page.items.count <= limit,
              MessagesEntryPage.validCursor(page.nextCursor), page.nextCursor == nil || page.nextCursor != cursor,
              page.items.allSatisfy({ item in
                  guard let link else { return true }
                  return item.website == link && item.website.base_url == link.base_url && item.website.source_name == link.source_name
              }), Set(page.items.map(\.id)).count == page.items.count else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func content(_ destination: StoryDestination) async throws -> Story {
        try requireContentReadContext(destination)
        return try await get(
            "api/v1/contents/\(urlPathComponent(destination.contentID))"
        )
    }

    func contentCapabilities(_ destination: StoryDestination) async throws -> StoryCapabilities {
        try requireContentReadContext(destination)
        return try await get(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/capabilities"
        )
    }

    func reactionSummary(_ destination: StoryDestination) async throws -> ReactionSummary {
        try requireContentReadContext(destination)
        return try await get("api/v1/reaction-summary", query: reactionQuery(destination))
    }

    func setReaction(_ destination: StoryDestination, kind: ReactionKind?) async throws {
        try requireContentReadContext(destination)
        let query = reactionQuery(destination)
        if let kind {
            try await jsonNoContent("api/v1/reaction", method: "PUT", query: query, body: ReactionMutation(kind: kind))
        } else {
            try await noContent("api/v1/reaction", method: "DELETE", query: query)
        }
    }

    private func requireContentReadContext(_ destination: StoryDestination) throws {
        switch destination.readContext {
        case .membership:
            guard !publicReadOnly else { throw BasstokTransportError.invalidResponse }
        case .officialPublic(let source):
            guard publicReadOnly, source.accountID == accountID, baseURL == OfficialPostsSource.origin else {
                throw BasstokTransportError.invalidResponse
            }
        }
    }

    private func reactionQuery(_ destination: StoryDestination) -> [URLQueryItem] {
        var query = [URLQueryItem(name: "content_id", value: destination.contentID)]
        if let commentID = destination.commentID { query.append(URLQueryItem(name: "comment_id", value: commentID)) }
        return query
    }

    func contentSubscription(_ destination: StoryDestination) async throws -> StorySubscription {
        try requireContentReadContext(destination)
        return try await get("api/v1/contents/\(urlPathComponent(destination.contentID))/subscription")
    }


    func setReaction(_ destination: ChatDestination, kind: ReactionKind?) async throws {
        guard let messageID = destination.messageID, !messageID.isEmpty else { throw URLError(.badURL) }
        let query = ownerQuery(destination.chatID) + [URLQueryItem(name: "chat_id", value: destination.chatID.chatID),
                     URLQueryItem(name: "message_id", value: messageID)]
        if let kind {
            try await jsonNoContent("api/v1/reaction", method: "PUT", query: query, body: ReactionMutation(kind: kind))
        } else {
            try await noContent("api/v1/reaction", method: "DELETE", query: query)
        }
    }

    func messageReactions(_ destination: ChatDestination) async throws -> [MessageReactionPerson] {
        guard let messageID = destination.messageID, !messageID.isEmpty else { throw URLError(.badURL) }
        let page: ResourcePage<MessageReactionPerson> = try await get("api/v1/reactions", query: ownerQuery(destination.chatID) + [
            URLQueryItem(name: "chat_id", value: destination.chatID.chatID), URLQueryItem(name: "message_id", value: messageID),
            URLQueryItem(name: "limit", value: "32")])
        guard page.nextOffset == nil, page.items.count <= 32,
              Set(page.items.map(\.member)).count == page.items.count,
              page.items.allSatisfy({ ActivityPush.validReference($0.member.accountID) && ActivityPush.validReference($0.member.memberID) }) else {
            throw URLError(.cannotParseResponse)
        }
        return page.items
    }

    func setContentSubscription(_ destination: StoryDestination, subscribed: Bool) async throws {
        try requireContentReadContext(destination)
        return try await noContent("api/v1/contents/\(urlPathComponent(destination.contentID))/subscription",
                            method: subscribed ? "PUT" : "DELETE")
    }

    func replaceAccountAudience(label: SystemLabel?) async throws -> Account {
        try await jsonRequest(
            "api/v1/account/audience",
            method: "PUT",
            body: SystemLabelSelection(label: label)
        )
    }

    func replaceContentModeration(
        _ destination: StoryDestination,
        label: SystemLabel?
    ) async throws -> Story {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/moderation",
            method: "PUT",
            body: SystemLabelSelection(label: label)
        )
    }

    func replaceContentAudience(
        _ destination: StoryDestination,
        label: SystemLabel?
    ) async throws -> Story {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/audience",
            method: "PUT",
            body: SystemLabelSelection(label: label)
        )
    }

    func setContentRepliesPaused(
        _ destination: StoryDestination,
        paused: Bool
    ) async throws -> Story {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/replies",
            method: "PUT",
            body: RepliesMutation(paused: paused)
        )
    }

    func setContentFeatured(
        _ destination: StoryDestination,
        featured: Bool
    ) async throws -> Story {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/featured",
            method: "PUT",
            body: FeaturedMutation(featured: featured)
        )
    }


    func editContentText(_ destination: StoryDestination, text: StoryTextEdit) async throws -> Story {
        try requireContentReadContext(destination)
        return try await jsonRequest("api/v1/contents/\(urlPathComponent(destination.contentID))/text",
                              method: "PUT", body: text)
    }

    func editCommentText(_ destination: StoryDestination, id: String, text: ReplyTextEdit) async throws -> Reply {
        try requireContentReadContext(destination)
        return try await jsonRequest("api/v1/contents/\(urlPathComponent(destination.contentID))/comments/\(urlPathComponent(id))/text",
                              method: "PUT", body: text)
    }

    func replaceCommentModeration(
        id: String,
        destination: StoryDestination,
        label: SystemLabel?
    ) async throws -> Reply {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/comments/\(urlPathComponent(id))/moderation",
            method: "PUT",
            body: SystemLabelSelection(label: label)
        )
    }

    func replaceMemberRole(id: String, label: SystemLabel?) async throws -> Member {
        try await jsonRequest(
            "api/v1/members/\(urlPathComponent(id))/role",
            method: "PUT",
            body: SystemLabelSelection(label: label)
        )
    }

    func setMemberSupporter(id: String, supporter: Bool) async throws -> Member {
        try await jsonRequest(
            "api/v1/members/\(urlPathComponent(id))/supporter",
            method: "PUT",
            body: SupporterMutation(supporter: supporter)
        )
    }

    func comments(
        for destination: StoryDestination,
        offset: UInt64 = 0,
        limit: Int = 50,
        newestFirst: Bool = false
    ) async throws -> ResourcePage<Reply> {
        try requireContentReadContext(destination)
        var query = pageQuery(offset: offset, limit: limit)
        query.append(URLQueryItem(name: "order", value: newestFirst ? "newest" : "oldest"))
        return try await get(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/comments",
            query: query
        )
    }

    func comment(id: String, destination: StoryDestination) async throws -> Reply {
        try requireContentReadContext(destination)
        return try await get("api/v1/contents/\(urlPathComponent(destination.contentID))/comments/\(urlPathComponent(id))")
    }

    func putComment(
        id: String,
        body: String,
        parentID: String?,
        assetIDs: [String],
        destination: StoryDestination
    ) async throws -> Reply {
        try requireContentReadContext(destination)
        return try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(destination.contentID))/comments/\(urlPathComponent(id))",
            method: "PUT",
            body: ReplyMutation(body: body, parentID: parentID, assetIDs: assetIDs)
        )
    }

    func createContent(
        id: String,
        title: String,
        body: String,
        labelIDs: [String],
        audience: SystemLabel? = nil
    ) async throws -> Story {
        try await jsonRequest(
            "api/v1/contents/\(urlPathComponent(id))",
            method: "PUT",
            body: StoryMutation(
                title: title, body: body, labelIDs: labelIDs,
                assetIDs: [], audience: audience
            )
        )
    }

    func beginContent(
        id: String,
        title: String,
        body: String,
        assetIDs: [String],
        labelIDs: [String],
        audience: SystemLabel? = nil
    ) async throws -> Story {
        return try await jsonRequest(
            "api/v1/content-drafts/\(urlPathComponent(id))",
            method: "PUT",
            body: StoryMutation(
                title: title, body: body, labelIDs: labelIDs,
                assetIDs: assetIDs, audience: audience
            )
        )
    }

    func uploadContentAsset(
        id: String,
        name: String,
        mediaType: String,
        data: Data,
        contentID: String
    ) async throws -> Asset {
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let query = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "media_type", value: mediaType),
        ]
        let response = try await request(
            "api/v1/content-drafts/\(urlPathComponent(contentID))/assets",
            method: "POST",
            query: query,
            body: data,
            contentType: "application/octet-stream",
            headers: ["Idempotency-Key": id]
        )
        return try decoder.decode(Asset.self, from: response)
    }

    func finalizeContent(id: String) async throws -> Story {
        let response = try await request(
            "api/v1/content-drafts/\(urlPathComponent(id))/publish",
            method: "POST",
        )
        return try decoder.decode(Story.self, from: response)
    }

    func search(_ queryText: String, offset: UInt64 = 0, limit: Int = 30) async throws -> ResourcePage<StorySearchHit> {
        var query = pageQuery(offset: offset, limit: limit)
        query.append(URLQueryItem(name: "q", value: queryText))
        return try await get("api/v1/search", query: query)
    }

    private func ownerQuery(_ chat: ChatLocator) -> [URLQueryItem] {
        [URLQueryItem(name: "owner_account_id", value: chat.ownerAccountID)]
    }

    private func requireOwnedChat(_ chat: ChatLocator) throws {
        guard chat.ownerAccountID == accountID else { throw BasstokTransportError.invalidResponse }
    }

    func memberContact() async throws -> MemberContact {
        try requireCurrentAuthorizationContext()
        return try await get("api/v1/member-access/contact")
    }


    func directChat(contact: PersonalContactTarget, expectedPeer: MemberIdentity? = nil) async throws -> Chat {
        let chat: Chat = try await jsonRequest("api/v1/direct-chats", method: "POST",
            body: DirectChatCreationInput(contact: contact, expectedRecipient: expectedPeer))
        guard chat.form.isLive else { throw BasstokTransportError.invalidResponse }
        return chat
    }

    func discoverDirectChat(contact: PersonalContactTarget) async throws -> DirectChatDiscovery {
        let query: URLQueryItem
        switch contact {
        case let .address(value): query = .init(name: "address", value: value.address)
        case let .phone(value):
            guard MemberPhone.validNumber(value) else { throw BasstokTransportError.invalidResponse }
            query = .init(name: "phone_number", value: value)
        }
        return try await get("api/v1/direct-chats", query: [query])
    }


    func privateMessagingProfile() async throws -> PrivateMessagingProfile? {
        do {
            let profile: PrivateMessagingProfile = try await privateMessagingRequest("api/v1/xmpp")
            guard profile.valid else { throw BasstokTransportError.invalidResponse }
            return profile
        } catch let error as BasstokAPIError where error.status == 404 {
            return nil
        }
    }

    func privateMessagingRecipient(_ contact: PersonalContactTarget) async throws -> PrivateMessagingRecipient {
        let query: URLQueryItem
        switch contact {
        case let .address(value): query = .init(name: "address", value: value.address)
        case let .phone(value):
            guard MemberPhone.validNumber(value) else { throw BasstokTransportError.invalidResponse }
            query = .init(name: "phone_number", value: value)
        }
        let recipient: PrivateMessagingRecipient = try await privateMessagingRequest("api/v1/xmpp/recipient", query: [query])
        guard recipient.valid else { throw BasstokTransportError.invalidResponse }
        return recipient
    }

    func privateMessagingInbox(owner: MemberIdentity, profile: PrivateMessagingProfile,
                               cursor: String?, limit: Int = 8) async throws -> PrivateMessagingInboxPage {
        guard owner.accountID == accountID, ActivityPush.validReference(owner.memberID), profile.valid,
              profile.archiveInbox == true, MessagesEntryPage.validCursor(cursor), (1...16).contains(limit)
        else { throw BasstokTransportError.invalidResponse }
        var query: [URLQueryItem] = [.init(name: "section", value: "encrypted_direct"),
                                     .init(name: "limit", value: String(limit))]
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let page: PrivateMessagingInboxPage = try await privateMessagingRequest("api/v1/member-access/messages",
            query: query, limit: 128 * 1024)
        let rows = page.encryptedDirect
        guard page.owner == owner, page.items.isEmpty, rows.count <= limit, MessagesEntryPage.validCursor(page.nextCursor),
              page.nextCursor == nil || page.nextCursor != cursor, Set(rows.map(\.id)).count == rows.count,
              Set(rows.map(\.peer.jid)).count == rows.count, Set(rows.map(\.peer.identity)).count == rows.count,
              rows.allSatisfy({ $0.isValid(owner: owner, profile: profile) })
        else { throw BasstokTransportError.invalidResponse }
        return page
    }


    func privateMessagingRooms(owner: MemberIdentity, profile: PrivateMessagingProfile,
                               cursor: String?) async throws -> PrivateMessagingRoomsPage {
        guard owner.accountID == accountID, profile.supportsEncryptedRooms, MessagesEntryPage.validCursor(cursor)
        else { throw BasstokTransportError.invalidResponse }
        let query = cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
        let page: PrivateMessagingRoomsPage = try await privateMessagingRequest("api/v1/xmpp/rooms",
            query: query, limit: 1024 * 1024)
        guard page.items.count <= 16, Set(page.items.map(\.id)).count == page.items.count,
              MessagesEntryPage.validCursor(page.nextCursor), page.nextCursor == nil || page.nextCursor != cursor,
              page.items.allSatisfy({ $0.valid(owner: owner, profile: profile) })
        else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func privateMessagingRoom(owner: MemberIdentity, profile: PrivateMessagingProfile,
                              id: PrivateMessagingRoomLocator) async throws -> PrivateMessagingRoom {
        guard owner.accountID == accountID, profile.supportsEncryptedRooms, id.valid
        else { throw BasstokTransportError.invalidResponse }
        let room: PrivateMessagingRoom = try await privateMessagingRequest(id.apiPath, limit: 64 * 1024)
        guard room.valid(owner: owner, profile: profile, expected: id)
        else { throw BasstokTransportError.invalidResponse }
        return room
    }

    func changePrivateMessagingRoomMember(owner: MemberIdentity, profile: PrivateMessagingProfile,
                                          room: PrivateMessagingRoom, member: MemberIdentity,
                                          remove: Bool) async throws -> PrivateMessagingRoom {
        struct Body: Encodable { let member: MemberIdentity }
        guard owner.accountID == accountID, !room.invited, room.founder == owner, member != owner,
              room.valid(owner: owner, profile: profile),
              let earlier = PrivateMessagingRecovery.decimal(room.membershipRevision)
        else { throw BasstokTransportError.invalidResponse }
        let command = remove ? "remove" : "invite"
        let updated: PrivateMessagingRoom = try await privateMessagingRequest("\(room.id.apiPath)/\(command)",
            method: "POST", limit: 64 * 1024, body: encoder.encode(Body(member: member)))
        guard updated.valid(owner: owner, profile: profile, expected: room.id), updated.founder == owner,
              let revision = PrivateMessagingRecovery.decimal(updated.membershipRevision), revision >= earlier
        else { throw BasstokTransportError.invalidResponse }
        let listed = updated.members.contains(member) || updated.invitations?.contains { $0.member == member } == true
        guard listed != remove else { throw BasstokTransportError.invalidResponse }
        return updated
    }

    func acceptPrivateMessagingRoom(owner: MemberIdentity, profile: PrivateMessagingProfile,
                                    room: PrivateMessagingRoom) async throws -> PrivateMessagingRoom {
        struct Body: Encodable { let invitation_id: String }
        guard owner.accountID == accountID, room.valid(owner: owner, profile: profile), room.invited,
              let invitation = room.invitationID
        else { throw BasstokTransportError.invalidResponse }
        let updated: PrivateMessagingRoom = try await privateMessagingRequest("\(room.id.apiPath)/accept",
            method: "POST", limit: 64 * 1024, body: encoder.encode(Body(invitation_id: invitation)))
        guard updated.valid(owner: owner, profile: profile, expected: room.id), !updated.invited,
              updated.founder == room.founder
        else { throw BasstokTransportError.invalidResponse }
        return updated
    }

    func privateMessagingRoomReceipt(profile: PrivateMessagingProfile, id: PrivateMessagingRoomLocator,
                                     origin: String, revision: String, devicesSHA256: String, expected: PrivateMessagingEnvelope)
            async throws -> PrivateMessagingRoomSentReceipt? {
        guard profile.supportsEncryptedRooms, id.valid, PrivateMessagingRoomLocator.validID(origin),
              PrivateMessagingRecovery.decimal(revision).map({ $0 > 0 }) == true,
              PrivateMessagingCredential.validHex(devicesSHA256), expected.validForRoom
        else { throw BasstokTransportError.invalidResponse }
        do {
            let receipt: PrivateMessagingRoomSentReceipt = try await privateMessagingRequest(
                "\(id.apiPath)/sent", query: [.init(name: "origin_id", value: origin)], limit: 192 * 1024)
            guard receipt.matches(origin: origin, revision: revision, devicesSHA256: devicesSHA256, expected: expected)
            else { throw BasstokTransportError.invalidResponse }
            return receipt
        } catch let error as BasstokAPIError where error.status == 404 && error.code == "xmpp_room_origin_absent" {
            return nil
        }
    }

    func privateMessagingCredentials() async throws -> PrivateMessagingCredentials {
        let list: PrivateMessagingCredentials = try await privateMessagingRequest("api/v1/xmpp/credentials")
        guard list.valid else { throw BasstokTransportError.invalidResponse }
        return list
    }

    func issuePrivateMessagingCredential(installation: PrivateMessagingInstallationProposal? = nil)
            async throws -> PrivateMessagingCredential {
        struct Body: Encodable { let installation: PrivateMessagingInstallationProposal }
        guard installation?.valid ?? true else { throw BasstokTransportError.invalidResponse }
        let body = try installation.map { try encoder.encode(Body(installation: $0)) }
        let credential: PrivateMessagingCredential = try await privateMessagingRequest("api/v1/xmpp/credentials",
            method: "POST", status: 201, body: body)
        guard credential.valid else { throw BasstokTransportError.invalidResponse }
        return credential
    }

    func revokePrivateMessagingCredential(_ id: String) async throws {
        guard PrivateMessagingCredential.validHex(id) else { throw BasstokTransportError.invalidResponse }
        let _: PrivateMessagingNoContent = try await privateMessagingRequest("api/v1/xmpp/credentials/\(id)",
            method: "DELETE", status: 204)
    }

    func privateMessagingRecoveryHead() async throws -> PrivateMessagingRecovery.Head {
        let head: PrivateMessagingRecovery.Head = try await privateMessagingRequest("api/v1/xmpp/recovery")
        guard head.valid else { throw BasstokTransportError.invalidResponse }
        return head
    }

    func privateMessagingRecoverySegment(cursor: String) async throws -> PrivateMessagingRecovery.Segment {
        guard PrivateMessagingRecovery.validCursor(cursor) else { throw BasstokTransportError.invalidResponse }
        let segment: PrivateMessagingRecovery.Segment = try await privateMessagingRequest("api/v1/xmpp/recovery",
            query: [.init(name: "cursor", value: cursor)], limit: PrivateMessagingRecovery.maximumResponseBytes)
        return segment
    }

    func appendPrivateMessagingRecovery(_ pending: PrivateMessagingRecovery.Pending,
                                        installation: PrivateMessagingCredential) async throws -> PrivateMessagingRecovery.Head {
        guard pending.valid, installation.valid else { throw BasstokTransportError.invalidResponse }
        let body = try PrivateMessagingRecovery.Append(pending, installation: installation).requestBody()
        let head: PrivateMessagingRecovery.Head = try await privateMessagingRequest("api/v1/xmpp/recovery",
            method: "POST", body: body)
        guard head.valid else { throw BasstokTransportError.invalidResponse }
        return head
    }

    func maintainPrivateMessagingRecovery(_ action: PrivateMessagingRecovery.Maintenance, revision: String,
        requestID: String?, installation: PrivateMessagingCredential) async throws -> PrivateMessagingRecovery.Head {
        guard PrivateMessagingRecovery.decimal(revision) != nil, installation.valid,
              action == .retire ? requestID == nil : requestID.map(PrivateMessagingRecovery.nonceID) == true
        else { throw BasstokTransportError.invalidResponse }
        let body = try encoder.encode(PrivateMessagingRecovery.MaintenanceRequest(revision: revision,
            requestID: requestID, installation: installation))
        let receipt: PrivateMessagingRecovery.MaintenanceReceipt = try await privateMessagingRequest(
            "api/v1/xmpp/recovery/" + action.rawValue, method: "POST", body: body)
        guard receipt.valid else { throw BasstokTransportError.invalidResponse }
        return receipt.selection
    }

    func privateMessagingStored(destination: String, origin: String,
                                content: PrivateMessagingEnvelope) async throws -> PrivateMessagingSentReceipt? {
        guard PrivateMessagingProfile.validJID(destination), PrivateMessagingEnvelope.validClientOrigin(origin), content.valid
        else { throw BasstokTransportError.invalidResponse }
        do {
            let receipt: PrivateMessagingSentReceipt = try await privateMessagingRequest("api/v1/xmpp/sent",
                query: [.init(name: "to", value: destination), .init(name: "origin_id", value: origin)],
                limit: 128 * 1024)
            guard receipt.to == destination, receipt.originID == origin, receipt.content == content,
                  PrivateMessagingCredential.validHex(receipt.archiveID),
                  receipt.recordedAtMS.map({
                      PrivateMessagingRecovery.decimal($0).map { (1...PrivateMessagingRecovery.maximumTimestamp).contains($0) } == true
                  }) ?? true
            else { throw BasstokTransportError.invalidResponse }
            return receipt
        } catch let error as BasstokAPIError where error.status == 404 {
            return nil
        }
    }

    private func privateMessagingRequest<Response: Decodable>(
        _ path: String, method: String = "GET", status: Int = 200, query: [URLQueryItem] = [], limit: Int = 4096,
        body: Data? = nil
    ) async throws -> Response {
        try requireCurrentAuthorizationContext()
        guard let context = authorizationContext, let origin = baseURL, origin.scheme == "https",
              let bearerToken, !bearerToken.isEmpty
        else { throw APIAuthorizationContextError.staleOrMissingContext }
        let url = try Self.endpointURL(baseURL: origin, path: path, query: query)
        let (data, response) = try await dataRequest(path, method: method, query: query, body: body,
            contentType: body == nil ? nil : "application/json", timeout: 10,
            maximumResponseBytes: limit, delegate: NoHTTPRedirects())
        try Task.checkCancellation()
        guard authorizationContext == context, baseURL == origin,
              let response = response as? HTTPURLResponse, response.statusCode == status, response.url == url
        else { throw BasstokTransportError.invalidResponse }
        if status == 204, data.isEmpty, let empty = PrivateMessagingNoContent() as? Response { return empty }
        do { return try decoder.decode(Response.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func messagesEntries(owner: MemberIdentity, folder: MessagesFolder, query: String = "", cursor: String? = nil,
                         community: MessagesEntryTarget? = nil, section: MessagesSection = .all, limit: Int = 50,
                         timeout: TimeInterval = 30) async throws -> MessagesEntryPage {
        // The default mixed section can trigger live source discovery. All
        // public callers use an explicit native or saved-community section.
        guard LinkedWebsiteAvailability.enabled || (section == .messages || section == .communities),
              community?.isAvailableInRelease != false else { throw CancellationError() }
        guard owner.accountID == accountID, ActivityPush.validReference(owner.memberID), query.utf8.count <= 256,
              !query.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }), MessagesEntryPage.validCursor(cursor),
              (1...100).contains(limit)
        else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        var parameters = [URLQueryItem(name: "folder", value: folder.rawValue), URLQueryItem(name: "limit", value: String(limit))]
        if section != .all { parameters.append(.init(name: "section", value: section.rawValue)) }
        if !query.isEmpty { parameters.append(.init(name: "query", value: query)) }
        if let cursor { parameters.append(.init(name: "cursor", value: cursor)) }
        if let community {
            guard community.isCommunity, community.isValid else { throw BasstokTransportError.invalidResponse }
            parameters.append(.init(name: "community", value: String(decoding: try encoder.encode(community), as: UTF8.self)))
        }
        let data = try await captured.request("api/v1/member-access/messages", query: parameters, timeout: timeout)
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let page = try decoder.decode(MessagesEntryPage.self, from: data)
        guard page.owner == owner, page.items.count <= limit, page.items.allSatisfy({
            guard $0.folder == folder else { return false }
            switch section {
            case .all: return true
            case .messages: return !$0.target.isCommunity
            case .communities: return $0.target.isCommunity
            case .xenforoConversations:
                guard case .xenforoConversation = $0.target else { return false }
                return $0.conversationIndex != nil
            }
        }),
              page.nextCursor == nil || page.nextCursor != cursor else { throw BasstokTransportError.invalidResponse }
        guard section == .all || section == .xenforoConversations || page.conversationIndexFailures.isEmpty else { throw BasstokTransportError.invalidResponse }
        if section == .communities {
            guard zip(page.items, page.items.dropFirst()).allSatisfy({ $0.0.observedAt >= $0.1.observedAt })
            else { throw BasstokTransportError.invalidResponse }
        }
        return LinkedWebsiteAvailability.enabled ? page : page.omittingUnavailableSources()
    }

    func messagesEntry(owner: MemberIdentity, target: MessagesEntryTarget) async throws -> MessagesRootEntry {
        guard target.isAvailableInRelease else { throw CancellationError() }
        guard owner.accountID == accountID, target.isValid else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/messages", query: [
            .init(name: "target", value: String(decoding: try encoder.encode(target), as: UTF8.self))])
        guard data.count <= 256 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let page = try decoder.decode(MessagesEntryPage.self, from: data)
        guard page.owner == owner, page.items.count == 1, let entry = page.items.first,
              entry.target == target, page.nextCursor == nil else { throw BasstokTransportError.invalidResponse }
        return entry
    }

    func fileMessagesEntry(_ attempt: MessagesFilingAttempt, timeout: TimeInterval = 30) async throws -> MessagesEntryFiling {
        guard attempt.target.isAvailableInRelease else { throw CancellationError() }
        guard attempt.owner.accountID == accountID, ActivityPush.validReference(attempt.owner.memberID),
              attempt.target.isValid, SMSInput.validRequestID(attempt.requestID), attempt.requestID == attempt.requestID.lowercased(),
              attempt.expectedRevision < UInt64.max else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/member-access/messages/filing", method: "PUT",
            body: encoder.encode(attempt), contentType: "application/json", headers: ["Idempotency-Key": attempt.requestID], timeout: timeout)
        guard data.count <= 8192 else { throw BasstokTransportError.payloadTooLarge }
        let result = try decoder.decode(MessagesEntryFiling.self, from: data)
        guard result.target == attempt.target, result.folder == attempt.folder, result.revision == attempt.expectedRevision + 1,
              result.sourceURL == attempt.source_url, result.selectionLabel == attempt.selection_label,
              !attempt.observe || result.observedAt > 0
        else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func permanentlyDeleteChat(_ attempt: MessagesChatDeletionAttempt, timeout: TimeInterval = 30) async throws -> MessagesChatDeletionResult {
        guard attempt.owner.accountID == accountID, ActivityPush.validReference(attempt.owner.memberID),
              MessagesEntryTarget.chat(attempt.chat).isValid, attempt.expectedRevision > 0, attempt.expectedRevision < UInt64.max,
              SMSInput.validRequestID(attempt.requestID), attempt.requestID == attempt.requestID.lowercased()
        else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        let data = try await captured.request("api/v1/member-access/messages/chat-deletions", method: "POST",
            body: encoder.encode(attempt), contentType: "application/json", headers: ["Idempotency-Key": attempt.requestID], timeout: timeout)
        guard data.count <= 2048 else { throw BasstokTransportError.payloadTooLarge }
        let result = try decoder.decode(MessagesChatDeletionResult.self, from: data)
        guard result.owner == attempt.owner, result.chat == attempt.chat, result.revision == attempt.expectedRevision + 1
        else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func chats(offset: UInt64 = 0, limit: Int = 50, recipientID: String? = nil) async throws -> ResourcePage<Chat> {
        var query = pageQuery(offset: offset, limit: limit)
        if let recipientID { query.append(.init(name: "recipient_id", value: recipientID)) }
        let page: ResourcePage<Chat> = try await get("api/v1/chats", query: query)
        if recipientID != nil {
            guard page.items.count <= 1, page.nextOffset == nil,
                  page.items.allSatisfy({ $0.form.isLive && ($0.participants.count != 1 || $0.title == nil) && $0.ownerAccountID == accountID &&
                      $0.participants.allSatisfy({ $0.member.accountID == accountID }) })
            else { throw BasstokTransportError.invalidResponse }
        }
        return page
    }

    func searchMessages(_ query: String, cursor: String? = nil, chatID: ChatLocator? = nil) async throws -> MessageSearchPage {
        guard !query.isEmpty, query.utf8.count <= 512, MessageSearchPage.validCursor(cursor)
        else { throw BasstokTransportError.invalidResponse }
        var parameters = [URLQueryItem(name: "limit", value: "50")]
        parameters.append(URLQueryItem(name: "q", value: query))
        if let cursor { parameters.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let chatID { parameters += ownerQuery(chatID) + [URLQueryItem(name: "chat_id", value: chatID.chatID)] }
        let page: MessageSearchPage = try await get("api/v1/messages/search", query: parameters)
        guard page.items.count <= 50, MessageSearchPage.validCursor(page.nextCursor),
              page.nextCursor == nil || page.nextCursor != cursor else { throw BasstokTransportError.invalidResponse }
        return page
    }





    func emailLabels() async throws -> [Label] { try await get("api/v1/member-access/email-labels") }

    func savedCommunities() async throws -> [SavedCommunity] {
        try await get("api/v1/member-access/communities")
    }


    func linkedWebsites() async throws -> [LinkedWebsite] { try await get("api/v1/member-access/linked-websites") }

    func websitePushStatus(_ link: LinkedWebsite) async throws -> WebsitePushStatus {
        let result: WebsitePushStatus = try await get("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/push")
        guard ["not_configured", "transport_registered", "unconfirmed"].contains(result.state) else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func registerWebsitePush(_ link: LinkedWebsite) async throws -> WebsitePushStatus {
        let result: WebsitePushStatus = try await jsonRequest(
            "api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/push", method: "POST",
            body: ["generation": link.generation, "consent_version": "website-server-push-1"])
        guard ["transport_registered", "unconfirmed"].contains(result.state) else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func discoverWebsite(baseURL: String) async throws -> WebsiteInstallation {
        try await jsonRequest("api/v1/member-access/linked-websites/discover", method: "POST", body: ["base_url": baseURL, "name": ""])
    }

    func addLinkedWebsite(baseURL: String, name: String, browserAuthorization: WebsiteBrowserAuthorization? = nil, deviceDocument: WebsiteDeviceDocument? = nil,
                          intent: WebsiteAddIntent = .connect) async throws -> LinkedWebsite {
        struct Input: Encodable {
            let base_url: String
            let name: String
            let browser_authorization: WebsiteBrowserAuthorization?
            let device_document: WebsiteDeviceDocument?
            let intent: WebsiteAddIntent?
        }
        return try await jsonRequest("api/v1/member-access/linked-websites", method: "POST",
            body: Input(base_url: baseURL, name: name, browser_authorization: browserAuthorization, device_document: deviceDocument,
                        intent: intent == .connect ? nil : intent))
    }

    func beginWebsiteAuthorization(_ id: String) async throws -> LinkedWebsite {
        try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(id))/authorization", method: "POST", body: [String: String]())
    }

    func readLinkedWebsite(_ link: LinkedWebsite, url: String, resource: XenForoResource? = nil, member: XenForoMemberID? = nil, post: XenForoPostID? = nil, searchQuery: String? = nil, presentation: WebsiteReadPresentation = .page, visibleThreads: [WebsiteThreadPreviewTarget] = [], timeout: TimeInterval = 30, deviceDocument: WebsiteDeviceDocument? = nil) async throws -> WebsiteReaderPage {
        struct Input: Encodable { let generation: String; let url: String; let resource: XenForoResource?; let presentation: WebsiteReadPresentation; let visible_threads: [WebsiteThreadPreviewTarget]; let member: XenForoMemberID?; let post: XenForoPostID?; let search_query: String?; let device_document: WebsiteDeviceDocument? }
        if let searchQuery {
            guard (1...512).contains(searchQuery.utf8.count), validWebsitePresentationText(searchQuery, maximum: 512),
                  resource == nil, member == nil, post == nil, presentation == .page else { throw BasstokTransportError.invalidResponse }
        }
        if let post {
            guard post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))), member == nil, presentation == .page else { throw BasstokTransportError.invalidResponse }
        }
        let page: WebsiteReaderPage = try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/read",
            method: "POST", body: Input(generation: link.generation, url: url, resource: resource, presentation: presentation, visible_threads: visibleThreads, member: member, post: post, search_query: searchQuery, device_document: deviceDocument), timeout: timeout)
        guard page.read_mode == link.read_mode else { throw BasstokTransportError.invalidResponse }
        if presentation == .search || searchQuery != nil, page.state == .ready, page.kind != .search { throw BasstokTransportError.invalidResponse }
        // Source sign-in/challenge/error states carry no body or resource.
        // A ready response must still prove the exact requested parent.
        guard page.state != .ready || ((resource == nil || page.resource == resource) && (member == nil || page.member_profile?.member == member) &&
            (post == nil || page.kind == .discussion && page.messages.contains(where: { $0.source == .post(post!) }))) else { throw BasstokTransportError.invalidResponse }
        return page
    }

    // Source form reads and
    // explicit Save remain distinct typed calls and never use the reader body.
    func readWebsitePostEdit(_ link: LinkedWebsite, target: XenForoPostEditTarget) async throws -> WebsitePostEditStatus {
        struct Input: Encodable { let action = "read"; let target: XenForoPostEditTarget }
        return try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/post-edit",
            method: "POST", body: Input(target: target))
    }
    func saveWebsitePostEdit(_ link: LinkedWebsite, target: XenForoPostEditTarget,
                             text: String, digest: String) async throws -> WebsitePostEditStatus {
        struct Input: Encodable {
            let action = "save"; let target: XenForoPostEditTarget; let text: String
            let expected_text_sha256: String; let consent_version = "website-server-post-edit-1"
        }
        return try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/post-edit",
            method: "POST", body: Input(target: target, text: text, expected_text_sha256: digest))
    }

    func readWebsiteImage(_ link: LinkedWebsite, pageURL: String, target: WebsiteImageTarget) async throws -> Data {
        struct Input: Encodable { let generation: String; let url: String; let target: WebsiteImageTarget }
        guard websiteReaderAddress(pageURL, baseURL: link.base_url) == pageURL else { throw BasstokTransportError.invalidResponse }
        let body = try encoder.encode(Input(generation: link.generation, url: pageURL, target: target))
        let (data, response) = try await dataRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/image",
            method: "POST", body: body, contentType: "application/json", timeout: 25, maximumResponseBytes: 1_048_576)
        guard !data.isEmpty, data.count <= 1_048_576, let http = response as? HTTPURLResponse,
              ["image/jpeg", "image/png", "image/gif", "image/webp"].contains(http.mimeType?.lowercased() ?? "")
        else { throw BasstokTransportError.invalidResponse }
        return data
    }

    func readWebsiteAttachment(_ link: LinkedWebsite, pageURL: String, attachment: WebsiteAttachment) async throws -> WebsiteAttachmentPayload {
        struct PostInput: Encodable {
            let generation: String; let url: String; let thread: XenForoThreadID; let post: XenForoPostID; let attachment: XenForoAttachmentID
        }
        struct ConversationMessageInput: Encodable {
            let generation: String; let url: String; let conversation: XenForoConversationID
            let message: XenForoConversationMessageID; let attachment: XenForoAttachmentID
        }
        guard websiteReaderAddress(pageURL, baseURL: link.base_url) == pageURL else { throw BasstokTransportError.invalidResponse }
        let body: Data
        let action: String
        switch attachment {
        case .post(let value):
            action = "post-attachment"
            body = try encoder.encode(PostInput(generation: link.generation, url: pageURL, thread: value.thread,
                                                post: value.post, attachment: value.attachment))
        case .conversationMessage(let value):
            guard link.hasVerifiedWebsiteIdentity else { throw BasstokTransportError.invalidResponse }
            action = "conversation-message-attachment"
            body = try encoder.encode(ConversationMessageInput(generation: link.generation, url: pageURL,
                conversation: value.conversation, message: value.message, attachment: value.attachment))
        }
        let (data, response) = try await dataRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/\(action)",
            method: "POST", body: body, contentType: "application/json", timeout: 25,
            maximumResponseBytes: WebsiteAttachmentPayload.maximumBytes)
        guard !data.isEmpty, data.count <= WebsiteAttachmentPayload.maximumBytes,
              let http = response as? HTTPURLResponse, let mime = http.mimeType,
              let mediaType = WebsiteAttachmentMediaType(rawValue: mime.lowercased()) else { throw BasstokTransportError.invalidResponse }
        return WebsiteAttachmentPayload(data: data, mediaType: mediaType)
    }

    func inspectWebsiteConversationCreation(_ link: LinkedWebsite, input: XenForoConversationCreationRequest) async throws -> XenForoConversationCreationAvailability? {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              websiteReaderAddress(input.url, baseURL: link.base_url) == input.url else { throw BasstokTransportError.invalidResponse }
        let value: XenForoConversationCreationAvailability? = try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/conversation-creation",
            method: "POST", body: input)
        if let value {
            guard value.source_name == input.source_name, value.url == input.url,
                  websiteReaderAddress(value.url, baseURL: link.base_url) == value.url else { throw BasstokTransportError.invalidResponse }
        }
        return value
    }

    func createWebsiteConversation(_ link: LinkedWebsite, input: XenForoConversationCreationInput) async throws -> WebsiteConversationCreationStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              websiteReaderAddress(input.url, baseURL: link.base_url) == input.url else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/conversations",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsiteConversationCreationStatus.self, from: data)
        if case .confirmed(_, let url) = result, websiteReaderAddress(url, baseURL: link.base_url) != url {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func inspectWebsiteDiscussionCreation(_ link: LinkedWebsite, input: XenForoDiscussionCreationRequest) async throws -> XenForoDiscussionCreationAvailability? {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              websiteReaderAddress(input.url, baseURL: link.base_url) == input.url else { throw BasstokTransportError.invalidResponse }
        let value: XenForoDiscussionCreationAvailability? = try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/discussion-creation",
            method: "POST", body: input)
        if let value {
            guard value.source_name == input.source_name, value.url == input.url,
                  websiteReaderAddress(value.url, baseURL: link.base_url) == value.url else { throw BasstokTransportError.invalidResponse }
        }
        return value
    }

    func createWebsiteDiscussion(_ link: LinkedWebsite, input: XenForoDiscussionCreationInput) async throws -> WebsiteDiscussionCreationStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              validXenForoID(input.forum.value), websiteReaderAddress(input.url, baseURL: link.base_url) == input.url,
              !input.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, input.title.utf8.count <= 1024,
              (!input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || input.attachments?.isEmpty == false), input.text.utf8.count <= 16384 else {
            throw BasstokTransportError.invalidResponse
        }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/discussions",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsiteDiscussionCreationStatus.self, from: data)
        if case .confirmed(_, let url) = result, websiteReaderAddress(url, baseURL: link.base_url) != url {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    // A single deliberate POST;
    // uncertain completion is never automatically replayed.
    func setWebsitePostReaction(_ link: LinkedWebsite, input: XenForoPostReactionInput) async throws -> WebsitePostReactionStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              validXenForoID(input.thread.value), input.post.value.hasPrefix("post-"),
              validXenForoID(String(input.post.value.dropFirst(5))),
              websiteReaderAddress(input.url, baseURL: link.base_url) == input.url else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/post-reaction",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsitePostReactionStatus.self, from: data)
        if case .confirmed(let thread, let post, let reaction) = result {
            guard thread == input.thread, post == input.post, reaction == input.reaction else { throw BasstokTransportError.invalidResponse }
        }
        return result
    }

    func setWebsiteThreadWatch(_ link: LinkedWebsite, input: XenForoThreadWatchInput) async throws -> WebsiteThreadWatchStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              validXenForoID(input.thread.value), websiteReaderAddress(input.url, baseURL: link.base_url) == input.url
        else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/thread-watch",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsiteThreadWatchStatus.self, from: data)
        if case .confirmed(let thread, let value, let url) = result {
            guard thread == input.thread, value == input.action.desired, websiteReaderAddress(url, baseURL: link.base_url) == url
            else { throw BasstokTransportError.invalidResponse }
        }
        return result
    }

    func replyToWebsiteThread(_ link: LinkedWebsite, input: XenForoThreadReplyInput) async throws -> WebsiteThreadReplyStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              websiteReaderAddress(input.url, baseURL: link.base_url) == input.url,
              (!input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || input.attachments?.isEmpty == false),
              input.text.utf8.count <= WebsiteReplyDraft.textLimit else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/thread-reply",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsiteThreadReplyStatus.self, from: data)
        if case .confirmed(_, let url) = result, websiteReaderAddress(url, baseURL: link.base_url) != url {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func replyToWebsiteConversation(_ link: LinkedWebsite, input: XenForoConversationReplyInput) async throws -> WebsiteConversationReplyStatus {
        guard input.generation == link.generation, input.source_name == link.source_name, link.hasVerifiedWebsiteIdentity,
              validXenForoID(input.conversation.value), websiteReaderAddress(input.url, baseURL: link.base_url) == input.url,
              (!input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || input.attachments?.isEmpty == false),
              input.text.utf8.count <= WebsiteReplyDraft.textLimit else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/xenforo/conversation-reply",
            method: "POST", body: try encoder.encode(input), contentType: "application/json", maximumResponseBytes: 8192)
        let result = try decoder.decode(WebsiteConversationReplyStatus.self, from: data)
        if case .confirmed(_, let url) = result, websiteReaderAddress(url, baseURL: link.base_url) != url {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func completeWebsiteAuthorization(_ link: LinkedWebsite, url: String, cookies: [WebsiteSessionCookie],
                                      consent: WebsiteBrowserConsent = .signedInSession) async throws -> WebsiteReaderPage {
        try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/authorization/complete", method: "POST",
            body: WebsiteAuthorizationInput(generation: link.generation, consent_version: consent, cookies: cookies, url: url))
    }

    func signInWebsite(_ link: LinkedWebsite, input: WebsiteNativeSignInInput) async throws -> WebsiteNativeSignInResponse {
        try await jsonRequest("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/authorization/sign-in", method: "POST", body: input)
    }

    func cancelWebsiteAuthorization(_ link: LinkedWebsite) async throws {
        try await jsonNoContent("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/authorization/cancel", method: "POST",
            body: ["generation": link.generation])
    }

    func removeLinkedWebsite(_ id: String) async throws {
        _ = try await request("api/v1/member-access/linked-websites/\(Self.pathSegment(id))", method: "DELETE")
    }

    func setWebsiteReadPosition(_ link: LinkedWebsite, url: String, message: WebsiteMessageIdentity) async throws {
        struct Input: Encodable { let generation: String; let url: String; let message: WebsiteMessageIdentity }
        try await jsonNoContent("api/v1/member-access/linked-websites/\(Self.pathSegment(link.id))/progress", method: "PUT",
            body: Input(generation: link.generation, url: url, message: message))
    }

    func saveCommunity(sourceAccountID: String, sourceToken: String, targetAccountID: String, targetToken: String) async throws -> SavedCommunity {
        try await jsonRequest("api/v1/member-access/communities", method: "POST", body: [
            "source_account_id": sourceAccountID, "source_session_token": sourceToken,
            "target_account_id": targetAccountID, "target_session_token": targetToken])
    }

    func reuseCommunityAdmission(sourceAccountID: String, sourceToken: String, targetAccountID: String, targetToken: String) async throws {
        try await jsonNoContent("api/v1/member-access/communities/reuse-admission", method: "POST", body: [
            "source_account_id": sourceAccountID, "source_session_token": sourceToken,
            "target_account_id": targetAccountID, "target_session_token": targetToken])
    }

    func createEmailLabel(name: String, requestID: String) async throws -> Label {
        try await jsonRequest("api/v1/member-access/email-labels", method: "POST", body: ["name": name],
            headers: ["Idempotency-Key": requestID])
    }


    func chat(id: ChatLocator) async throws -> Chat {
        try await get("api/v1/chats/\(urlPathComponent(id.chatID))", query: ownerQuery(id))
    }

    func confirmPrivateChatImportOwner(_ owner: MemberIdentity) async throws {
        try requireCurrentAuthorizationContext()
        guard accountID == owner.accountID, let origin = baseURL else {
            throw BasstokTransportError.invalidResponse
        }
        let context: AccountContext = try await get("api/v1/context", authenticated: false)
        guard context.accountID == owner.accountID,
              try Self.normalizeCommunityAddress(context.authenticationOrigin, allowLocalHTTP: Self.allowsLocalHTTP) == origin else {
            throw BasstokTransportError.invalidResponse
        }
        let principal = try await validateSession()
        guard principal.memberID == owner.memberID, principal.admitted else {
            throw BasstokTransportError.invalidResponse
        }
        let phone = try await accountPhone()
        try requireCurrentAuthorizationContext()
        guard phone.verifiedPhone != nil, accountID == owner.accountID, baseURL == origin else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func preparePrivateChatHistory(_ declaration: ChatHistoryDeclaration,
                                  owner: MemberIdentity) async throws -> PrivateChatHistorySelection {
        try await confirmPrivateChatImportOwner(owner)
        let data = try await request("api/v1/private-chat-histories/prepare", method: "POST",
            body: try encoder.encode(declaration), contentType: "application/json", maximumResponseBytes: 2 * 1024 * 1024)
        let selection = try decoder.decode(PrivateChatHistorySelection.self, from: data)
        try requireCurrentAuthorizationContext()
        guard accountID == owner.accountID else { throw BasstokTransportError.invalidResponse }
        return try selection.checked(owner: owner, declaration: declaration)
    }

    func publishPrivateChatHistory(_ preparation: PrivateChatHistoryPreparation,
                                  source: ChatHistorySource) async throws -> Chat {
        try await confirmPrivateChatImportOwner(preparation.owner)
        let body = try encoder.encode(["source": source])
        let data: Data
        do {
            data = try await request("api/v1/private-chat-histories/\(urlPathComponent(preparation.locator.chatID))/publish",
                method: "POST", body: body, contentType: "application/json", timeout: 1900,
                maximumResponseBytes: 2 * 1024 * 1024)
        } catch {
            try Task.checkCancellation()
            if let failure = error as? BasstokAPIError {
                guard failure.status >= 500 else { throw error }
            } else {
                guard let failure = error as? URLError, failure.code != .cancelled else { throw error }
            }
            let bytes = try await request("api/v1/chats/\(urlPathComponent(preparation.locator.chatID))",
                query: ownerQuery(preparation.locator), maximumResponseBytes: 2 * 1024 * 1024)
            let selected = try decoder.decode(Chat.self, from: bytes)
            return try checkedPrivateChatPublication(selected, preparation: preparation, source: source)
        }
        let selected = try decoder.decode(Chat.self, from: data)
        return try checkedPrivateChatPublication(selected, preparation: preparation, source: source)
    }

    private func checkedPrivateChatPublication(_ chat: Chat, preparation: PrivateChatHistoryPreparation,
                                              source: ChatHistorySource) throws -> Chat {
        try requireCurrentAuthorizationContext()
        _ = try PrivateChatHistorySelection.published(chat).checked(owner: preparation.owner, declaration: preparation.declaration)
        guard chat.locator == preparation.locator, chat.form.imported?.source == source,
              accountID == preparation.owner.accountID else { throw BasstokTransportError.invalidResponse }
        return chat
    }

    func messages(
        chatID: ChatLocator,
        offset: UInt64 = 0,
        limit: Int = 50,
        newestFirst: Bool = false
    ) async throws -> ResourcePage<Message> {
        var query = pageQuery(offset: offset, limit: limit)
        query.append(URLQueryItem(name: "order", value: newestFirst ? "newest" : "oldest"))
        return try await get("api/v1/chats/\(urlPathComponent(chatID.chatID))/messages", query: ownerQuery(chatID) + query)
    }


    func messageWindow(chatID: ChatLocator, position: ChatMessageWindowPosition = .latest,
                       limit: Int = 50) async throws -> ChatMessageWindow {
        guard (1...100).contains(limit), position.messageID.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true,
              position.cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        var query = ownerQuery(chatID) + [URLQueryItem(name: "position", value: position.name),
            URLQueryItem(name: "limit", value: String(limit))]
        if let identifier = position.messageID { query.append(URLQueryItem(name: "message_id", value: identifier)) }
        if let cursor = position.cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let result: ChatMessageWindow = try await get("api/v1/chats/\(urlPathComponent(chatID.chatID))/messages/window", query: query)
        guard result.items.count <= limit else { throw BasstokTransportError.invalidResponse }
        if let cursor = position.cursor,
           [result.earlierCursor, result.laterCursor, result.unreadCursor].contains(cursor) {
            throw BasstokTransportError.invalidResponse
        }
        if case let .around(identifier) = position, !result.items.contains(where: { $0.id == identifier }) {
            throw BasstokTransportError.invalidResponse
        }
        switch position {
        case let .before(identifier), let .after(identifier):
            guard !result.items.contains(where: { $0.id == identifier }) else { throw BasstokTransportError.invalidResponse }
        default: break
        }
        return result
    }

    func sendMessage(
        id: String,
        body: String,
        assetIDs: [String],
        chatID: ChatLocator,
        location: MessageLocation? = nil,
        replyTo: MessageReplyTarget? = nil,
        forwardFrom: MessageForwardSource? = nil
    ) async throws -> Message {
        try await jsonRequest(
            "api/v1/chats/\(urlPathComponent(chatID.chatID))/messages",
            method: "POST", query: ownerQuery(chatID),
            body: MessageMutation(body: forwardFrom == nil ? body : "", assetIDs: forwardFrom == nil ? assetIDs : [],
                                  location: forwardFrom == nil ? location : nil, replyTo: forwardFrom == nil ? replyTo : nil,
                                  forwardFrom: forwardFrom),
            headers: ["Idempotency-Key": id]
        )
    }

    func deleteMessage(chatID: ChatLocator, messageID: String) async throws -> Message {
        try await jsonRequest("api/v1/chats/\(urlPathComponent(chatID.chatID))/messages/\(urlPathComponent(messageID))",
                              method: "DELETE", query: ownerQuery(chatID), body: Optional<String>.none)
    }

    func sendTyping(chatID: ChatLocator) async throws {
        try Task.checkCancellation()
        try await noContent(
            "api/v1/chats/\(urlPathComponent(chatID.chatID))/typing",
            method: "POST", query: ownerQuery(chatID)
        )
    }

    func mailbox(owner: MemberIdentity, create: Bool = false) async throws -> Mailbox {
        try requireCurrentAuthorizationContext()
        let value: Mailbox
        if create {
            value = try await jsonRequest("api/v1/mailbox", method: "POST", body: [String: String]())
        } else {
            value = try await get("api/v1/mailbox")
        }
        guard value.isValid, value.owner == owner, owner.accountID == accountID else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func mailboxEmails(mailbox: Mailbox, query: MailboxEmailQuery = .init(),
                       before: UInt64? = nil, limit: Int = 50) async throws -> MailboxEmailPage {
        let fields = try mailboxEmailFields(mailbox: mailbox, query: query, before: before, limit: limit)
        let page: MailboxEmailPage = try await get("api/v1/mailbox/emails", query: fields)
        let sequences = page.items.map(\.email.sequence)
        guard page.items.count <= limit, Set(page.items.map(\.id)).count == page.items.count,
              Set(sequences).count == sequences.count, sequences == sequences.sorted(by: >),
              page.items.allSatisfy({ $0.isValid(in: mailbox) }),
              before.map({ cursor in sequences.allSatisfy { $0 < cursor } }) ?? true,
              page.nextBefore.map({ next in next > 0 && (before.map { next < $0 } ?? true) }) ?? true,
              query.threadID.map({ thread in page.items.allSatisfy { $0.threadID == thread } }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func mailboxSummaries(mailbox: Mailbox, query: MailboxEmailQuery = .init(),
                          before: UInt64? = nil, limit: Int = 50) async throws -> MailboxSummaryPage {
        let fields = try mailboxEmailFields(mailbox: mailbox, query: query, before: before, limit: limit)
        let page: MailboxSummaryPage = try await get("api/v1/mailbox/email-summaries", query: fields)
        let sequences = page.items.map(\.sequence)
        guard page.items.count <= limit, Set(page.items.map(\.id)).count == page.items.count,
              Set(sequences).count == sequences.count, sequences == sequences.sorted(by: >),
              page.items.allSatisfy({ row in row.isValid(in: mailbox) &&
                  (query.folder == nil || row.organization.folder == query.folder) &&
                  (query.read == nil || row.organization.read == query.read) &&
                  (query.starred == nil || row.organization.starred == query.starred) &&
                  (query.labelID.map(row.organization.labelIDs.contains) ?? true) &&
                  (query.threadID == nil || row.threadID == query.threadID) }),
              before.map({ cursor in sequences.allSatisfy { $0 < cursor } }) ?? true,
              page.nextBefore.map({ next in next > 0 && (before.map { next < $0 } ?? true) && sequences.allSatisfy { next <= $0 } }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        return page
    }

    private func mailboxEmailFields(mailbox: Mailbox, query: MailboxEmailQuery,
                                    before: UInt64?, limit: Int) throws -> [URLQueryItem] {
        try requireCurrentAuthorizationContext()
        guard mailbox.isValid, mailbox.owner.accountID == accountID, (1...100).contains(limit),
              query.query.utf8.count <= 512,
              !query.query.utf8.contains(where: { $0 < 32 || $0 == 127 }),
              query.labelID.map(ActivityPush.validReference) ?? true,
              query.threadID.map({ $0.utf8.count == 64 && $0.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) }) ?? true,
              before.map({ $0 > 0 }) ?? true else { throw BasstokTransportError.invalidResponse }
        var fields = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { fields.append(.init(name: "before_sequence", value: String(before))) }
        if let folder = query.folder { fields.append(.init(name: "folder", value: folder.rawValue)) }
        if !query.query.isEmpty { fields.append(.init(name: "q", value: query.query)) }
        if let read = query.read { fields.append(.init(name: "read", value: String(read))) }
        if let starred = query.starred { fields.append(.init(name: "starred", value: String(starred))) }
        if let labelID = query.labelID { fields.append(.init(name: "label_id", value: labelID)) }
        if let threadID = query.threadID { fields.append(.init(name: "thread_id", value: threadID)) }
        return fields
    }

    func mailboxEmail(_ locator: EmailLocator, mailbox: Mailbox) async throws -> MailboxEmailPresentation {
        try requireCurrentAuthorizationContext()
        guard locator.mailbox == mailbox.locator, mailbox.owner.accountID == accountID,
              locator.sequence > 0, ActivityPush.validReference(locator.emailID) else {
            throw BasstokTransportError.invalidResponse
        }
        let value: MailboxEmailPresentation = try await get("api/v1/mailbox/emails/\(Self.pathSegment(locator.emailID))",
            query: [.init(name: "sequence", value: String(locator.sequence))])
        guard value.isValid(in: mailbox), value.email.id == locator.emailID,
              value.email.sequence == locator.sequence else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func mailboxEmailUnsubscribe(_ locator: EmailLocator, mailbox: Mailbox,
                                 confirming offer: EmailUnsubscribeView? = nil) async throws -> EmailUnsubscribeView {
        try requireCurrentAuthorizationContext()
        guard locator.mailbox == mailbox.locator, mailbox.owner.accountID == accountID,
              locator.sequence > 0, ActivityPush.validReference(locator.emailID) else {
            throw BasstokTransportError.invalidResponse
        }
        let path = "api/v1/mailbox/emails/\(Self.pathSegment(locator.emailID))/unsubscribe"
        let value: EmailUnsubscribeView
        if let offer {
            guard offer.isValid, offer.available else { throw BasstokTransportError.invalidResponse }
            struct Input: Encodable { let sequence: UInt64; let source_sha256: String; let confirmed: Bool }
            value = try await jsonRequest(path, method: "POST",
                body: Input(sequence: locator.sequence, source_sha256: offer.sourceSHA256, confirmed: true))
            guard !value.available, value.attempt != nil, value.sourceSHA256 == offer.sourceSHA256 else {
                throw BasstokTransportError.invalidResponse
            }
        } else {
            value = try await get(path, query: [.init(name: "sequence", value: String(locator.sequence))])
        }
        guard value.isValid else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func deleteMailboxEmail(id: String, sequence: UInt64) async throws {
        try requireCurrentAuthorizationContext()
        guard sequence > 0, ActivityPush.validReference(id) else { throw BasstokTransportError.invalidResponse }
        let (data, response) = try await dataRequest("api/v1/mailbox/emails/\(Self.pathSegment(id))", method: "DELETE",
            query: [.init(name: "sequence", value: String(sequence))], maximumResponseBytes: 4096)
        try requireCurrentAuthorizationContext()
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else { throw BasstokTransportError.invalidResponse }
    }

    func changeMailboxEmail(_ locator: EmailLocator, mailbox: Mailbox,
                            change: MailboxEmailChange) async throws -> MailboxEmailPresentation {
        try requireCurrentAuthorizationContext()
        guard locator.mailbox == mailbox.locator, mailbox.owner.accountID == accountID,
              locator.sequence > 0, ActivityPush.validReference(locator.emailID) else {
            throw BasstokTransportError.invalidResponse
        }
        let path = "api/v1/mailbox/emails/\(Self.pathSegment(locator.emailID))"
        let value: MailboxEmailPresentation
        switch change {
        case let .folder(folder):
            struct Input: Encodable { let sequence: UInt64; let folder: EmailFolder }
            value = try await jsonRequest(path + "/folder", method: "POST", body: Input(sequence: locator.sequence, folder: folder))
        case let .read(read):
            struct Input: Encodable { let sequence: UInt64; let read: Bool }
            value = try await jsonRequest(path + "/read", method: "POST", body: Input(sequence: locator.sequence, read: read))
        case let .star(starred):
            struct Input: Encodable { let sequence: UInt64; let starred: Bool }
            value = try await jsonRequest(path + "/star", method: "POST", body: Input(sequence: locator.sequence, starred: starred))
        case let .labels(labelIDs):
            guard labelIDs.count <= 16, Set(labelIDs).count == labelIDs.count,
                  labelIDs.allSatisfy(ActivityPush.validReference) else { throw BasstokTransportError.invalidResponse }
            struct Input: Encodable { let sequence: UInt64; let label_ids: [String] }
            value = try await jsonRequest(path + "/labels", method: "POST", body: Input(sequence: locator.sequence, label_ids: labelIDs))
        }
        guard value.isValid(in: mailbox), value.email.id == locator.emailID,
              value.email.sequence == locator.sequence else { throw BasstokTransportError.invalidResponse }
        let organization = value.email.organization
        let applied: Bool
        switch change {
        case let .folder(folder): applied = organization.folder == folder
        case let .read(read): applied = organization.read == read
        case let .star(starred): applied = organization.starred == starred
        case let .labels(labels): applied = Set(organization.labelIDs) == Set(labels)
        }
        guard applied else { throw BasstokTransportError.invalidResponse }
        return value
    }


    func protonConnect(_ action: ProtonConnectAction) async throws -> ProtonConnectStatus {
        try requireCurrentAuthorizationContext()
        let result: ProtonConnectStatus
        if case let .poll(identifier) = action {
            result = try await get("api/v1/mailbox/proton-connect", query: [.init(name: "attempt_id", value: identifier)])
        } else {
            result = try await jsonRequest("api/v1/mailbox/proton-connect", method: "POST", body: action)
        }
        guard result.isValid else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func protonConnectReceipt(snapshotID: String) async throws -> ProtonPublicationReceipt {
        try requireCurrentAuthorizationContext()
        let result: ProtonPublicationReceipt = try await get("api/v1/mailbox/import/receipt", query: [.init(name: "snapshot", value: snapshotID)])
        guard result.isValid, result.key.snapshotID == snapshotID else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func mailboxReceiving(_ action: MailboxReceivingAction = .load) async throws -> MailboxReceiving {
        try requireCurrentAuthorizationContext()
        let path = "api/v1/mailbox/receiving"
        let value: MailboxReceiving
        switch action {
        case .load: value = try await get(path)
        case let .prepare(address):
            guard newMessageEmailAddress(address) != nil else { throw BasstokTransportError.invalidResponse }
            value = try await get(path, query: [.init(name: "address", value: address)])
        case let .connect(input):
            guard input.isValid else { throw BasstokTransportError.invalidResponse }
            value = try await jsonRequest(path, method: "PUT", body: input)
        case let .check(connectionID): value = try await jsonRequest(path + "/check", method: "POST", body: ["connection_id": connectionID])
        case let .disconnect(connectionID): value = try await jsonRequest(path, method: "DELETE", body: ["connection_id": connectionID])
        case let .authorize(provider, address, sending):
            guard address == nil || address.flatMap(newMessageEmailAddress) != nil else { throw BasstokTransportError.invalidResponse }
            struct Input: Encodable { let address: String?; let sending: Bool }
            value = try await jsonRequest(path + "/" + provider.rawValue, method: "POST", body: Input(address: address, sending: sending))
        case let .completeAuthorization(provider, id):
            value = try await jsonRequest(path + "/" + provider.rawValue + "/complete", method: "POST", body: ["authorization_id": id])
        case let .cancelAuthorization(provider, id):
            value = try await jsonRequest(path + "/" + provider.rawValue, method: "DELETE", body: ["authorization_id": id])
        }
        guard value.isValid else { throw BasstokTransportError.invalidResponse }
        if case let .prepare(address) = action {
            guard let setup = value.setup, personalEmailRecipients(address) == [setup.address] else { throw BasstokTransportError.invalidResponse }
        }
        if let authorization = value.authorization {
            guard let baseURL, authorization.isValid(origin: baseURL) else { throw BasstokTransportError.invalidResponse }
        }
        return value
    }

    func mailboxSending(action: EmailSendingAction = .load) async throws -> EmailSending {
        try requireCurrentAuthorizationContext()
        let path = "api/v1/mailbox/sending"
        let value: EmailSending
        switch action {
        case .load: value = try await get(path)
        case let .prepare(address):
            guard let address = newMessageEmailAddress(address), let normalized = personalEmailRecipients(address)?.first else {
                throw BasstokTransportError.invalidResponse
            }
            value = try await get(path, query: [.init(name: "address", value: normalized)])
        case let .configure(configuration, connectionID):
            guard configuration.isValid,
                  connectionID.isEmpty || ActivityPush.validReference(connectionID) else { throw BasstokTransportError.invalidResponse }
            struct Input: Encodable { let configuration: AccountEmailInput; let connection_id: String }
            let input = Input(configuration: configuration, connection_id: connectionID)
            guard try encoder.encode(input).count <= 16384 else { throw BasstokTransportError.invalidResponse }
            value = try await jsonRequest(path, method: "PUT", body: input)
        case let .disconnect(connectionID):
            value = try await jsonRequest(path, method: "DELETE", body: ["connection_id": connectionID])
        }
        guard value.senders.count <= 16, Set(value.senders.map(\.connectionID)).count == value.senders.count,
              value.senders.allSatisfy({ sender in
                  ActivityPush.validReference(sender.connectionID) && newMessageEmailAddress(sender.address) == sender.address &&
                      (sender.method == .smtp ? sender.smtp.map { $0.sender == sender.address && $0.isValid } == true : sender.smtp == nil)
              }),
              value.setup.map({ value.canManage && $0.isValid }) ?? true,
              value.defaultSender.map({ value.canManage && $0.isValid(senders: value.senders) }) ?? !value.canManage
        else { throw BasstokTransportError.invalidResponse }
        if case let .prepare(address) = action {
            guard let setup = value.setup, personalEmailRecipients(address) == [setup.address] else { throw BasstokTransportError.invalidResponse }
        } else if value.setup != nil { throw BasstokTransportError.invalidResponse }
        return value
    }

    // Only explicit writer contention may
    // repeat this exact create/save; neither sends nor uncertain failures retry.
    func saveMailboxDraft(mailbox: Mailbox, saved: Email?, creationID: String, input: MailboxDraftInput,
                          timeout: TimeInterval = 30, admitted: @Sendable () async throws -> Void) async throws -> Email {
        try requireCurrentAuthorizationContext()
        guard mailbox.owner.accountID == accountID else { throw BasstokTransportError.invalidResponse }
        guard timeout.isFinite, timeout > 0, timeout <= 30 else { throw URLError(.timedOut) }
        let source = try capturedSession()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        let path: String
        let method: String
        let body: Data
        let headers: [String: String]
        if let saved, let draft = saved.savedDraft {
            struct Change: Encodable { let sequence: UInt64; let revision: UInt64; let input: MailboxDraftInput }
            path = "api/v1/mailbox/drafts/\(Self.pathSegment(saved.id))"
            method = "PUT"
            body = try encoder.encode(Change(sequence: saved.sequence, revision: draft.revision, input: input))
            headers = [:]
        } else {
            path = "api/v1/mailbox/drafts"
            method = "POST"
            body = try encoder.encode(input)
            headers = ["Idempotency-Key": creationID]
        }
        var retries = 0
        let response: Data
        while true {
            try Task.checkCancellation()
            try await admitted()
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let budget = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard budget > 0 else { throw URLError(.timedOut) }
            do {
                response = try await source.request(path, method: method, body: body,
                    contentType: "application/json", headers: headers, timeout: budget)
                break
            } catch let error as BasstokAPIError {
                let delay = error.retryAfter ?? 1
                guard error.status == 409, error.code == "update_in_progress", error.retryable, retries < 2,
                      delay.isFinite, delay > 0, delay <= 1 else { throw error }
                let pause = Duration.milliseconds(Int64((delay * 1000).rounded(.up)))
                guard ContinuousClock.now.advanced(by: pause) < deadline else { throw error }
                retries += 1
                try await Task.sleep(for: pause)
            }
        }
        try Task.checkCancellation()
        try await admitted()
        let value: MailboxEmailPresentation
        do { value = try decoder.decode(MailboxEmailPresentation.self, from: response) }
        catch { throw BasstokTransportError.invalidResponse }
        guard value.isValid(in: mailbox), value.email.savedDraft?.stage == .editing,
              value.email.savedDraft?.creationID == creationID, value.email.savedDraft?.connectionID == input.connectionID,
              value.email.savedDraft?.recipient == input.recipient, value.email.savedDraft?.replyTo == input.replyTo,
              value.email.savedDraft?.cc == input.cc, value.email.savedDraft?.bcc == input.bcc,
              value.email.savedDraft?.replyToAddresses == input.replyToAddresses,
              value.email.subject == input.subject, value.email.body == input.body,
              value.email.assets.map(\.id) == input.assetIDs else { throw BasstokTransportError.invalidResponse }
        return value.email
    }

    func discardMailboxDraft(mailbox: Mailbox, saved: Email) async throws {
        try requireCurrentAuthorizationContext()
        guard mailbox.owner.accountID == accountID, saved.isValid(in: mailbox),
              let draft = saved.savedDraft else { throw BasstokTransportError.invalidResponse }
        struct Revision: Encodable { let sequence: UInt64; let revision: UInt64 }
        let value: MailboxEmailPresentation = try await jsonRequest("api/v1/mailbox/drafts/\(Self.pathSegment(saved.id))/discard", method: "POST",
            body: Revision(sequence: saved.sequence, revision: draft.revision))
        guard value.isValid(in: mailbox), value.email.savedDraft?.stage == .discarded else { throw BasstokTransportError.invalidResponse }
    }


    func inspectMailboxDraft(mailbox: Mailbox, saved: Email) async throws -> MailboxEmailPresentation {
        try requireCurrentAuthorizationContext()
        guard mailbox.owner.accountID == accountID, saved.isValid(in: mailbox),
              let draft = saved.savedDraft else { throw BasstokTransportError.invalidResponse }
        try Task.checkCancellation()
        struct Revision: Encodable { let sequence: UInt64; let revision: UInt64 }
        let value: MailboxEmailPresentation = try await jsonRequest("api/v1/mailbox/drafts/\(Self.pathSegment(saved.id))/check", method: "POST",
            body: Revision(sequence: saved.sequence, revision: draft.revision))
        try Task.checkCancellation()
        guard value.isValid(in: mailbox) else { throw BasstokTransportError.invalidResponse }
        if let inspected = value.email.savedDraft {
            guard value.email.id == saved.id, value.email.sequence == saved.sequence,
                  inspected.creationID == draft.creationID, inspected.creationSHA256 == draft.creationSHA256,
                  inspected.revision == draft.revision else { throw BasstokTransportError.invalidResponse }
        } else {
            // Engine validates the private qualified submission identity/digest; they are not native DTO fields.
            guard value.email.outgoing != nil, value.email.id != saved.id, value.email.sequence > saved.sequence else {
                throw BasstokTransportError.invalidResponse
            }
            switch draft.state {
            case .submitting, .scheduled: break
            case let .completed(_, sent):
                guard value.email.id == sent.emailID, value.email.sequence == sent.sequence else {
                    throw BasstokTransportError.invalidResponse
                }
            case .editing, .discarded: throw BasstokTransportError.invalidResponse
            }
        }
        return value
    }

    func reopenMailboxDraft(mailbox: Mailbox, saved: Email) async throws -> MailboxEmailPresentation {
        try requireCurrentAuthorizationContext()
        guard mailbox.owner.accountID == accountID, saved.isValid(in: mailbox),
              let draft = saved.savedDraft else { throw BasstokTransportError.invalidResponse }
        struct Revision: Encodable { let sequence: UInt64; let revision: UInt64 }
        let value: MailboxEmailPresentation = try await jsonRequest("api/v1/mailbox/drafts/\(Self.pathSegment(saved.id))/edit", method: "POST",
            body: Revision(sequence: saved.sequence, revision: draft.revision))
        guard value.isValid(in: mailbox), value.email.id == saved.id, value.email.sequence == saved.sequence,
              let recovered = value.email.savedDraft, recovered.creationID == draft.creationID,
              recovered.creationSHA256 == draft.creationSHA256 else { throw BasstokTransportError.invalidResponse }
        switch recovered.state {
        case .editing:
            guard recovered.revision == draft.revision + 1 else { throw BasstokTransportError.invalidResponse }
        case .completed:
            guard recovered.revision == draft.revision else { throw BasstokTransportError.invalidResponse }
        default: throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func scheduleMailboxEmail(mailbox: Mailbox, id: String, input: MailboxSendInput, sendAt: Date) async throws -> ScheduledBatch {
        try requireCurrentAuthorizationContext()
        guard mailbox.isValid, mailbox.owner.accountID == accountID, input.isValid,
              UUID(uuidString: id)?.uuidString.lowercased() == id, sendAt.timeIntervalSince1970.isFinite,
              try encoder.encode(input).count <= 65536 else { throw BasstokTransportError.invalidResponse }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        struct Request: Encodable {
            let method = "POST"
            let path = "/api/v1/mailbox/send"
            let idempotency_key: String
            let body: MailboxSendInput
        }
        struct Item: Encodable { let execute_at: String; let request: Request }
        struct Batch: Encodable { let requests: [Item] }
        let result: ScheduledBatch = try await jsonRequest("api/v1/schedules/\(Self.pathSegment(id))", method: "PUT",
            body: Batch(requests: [Item(execute_at: formatter.string(from: sendAt), request: Request(idempotency_key: input.draft?.creationID ?? id, body: input))]))
        guard result.id == id, result.isMailboxEmail else { throw BasstokTransportError.invalidResponse }
        return result
    }





    func scheduledBatch(id: String) async throws -> ScheduledBatch {
        let result: ScheduledBatch = try await get("api/v1/schedules/\(urlPathComponent(id))")
        guard result.id == id else { throw BasstokTransportError.invalidResponse }
        return result
    }


    func ownedSchedules(pendingOnly: Bool = false) async throws -> [ScheduledBatch] {
        let result: [ScheduledBatch] = try await get("api/v1/schedules",
            query: pendingOnly ? [URLQueryItem(name: "pending", value: "true")] : [])
        guard result.count <= 1024, Set(result.map(\.id)).count == result.count else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }


    func scheduleMessage(chatID: ChatLocator, id: String, input: MessageMutation,
                         sendAt: Date) async throws -> ScheduledBatch {
        guard UUID(uuidString: id)?.uuidString.lowercased() == id,
              sendAt.timeIntervalSince1970.isFinite else { throw BasstokTransportError.invalidResponse }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let timestamp = formatter.string(from: sendAt)
        guard timestamp.utf8.count == 20, timestamp.hasSuffix("Z") else { throw BasstokTransportError.invalidResponse }
        struct Request: Encodable {
            let method = "POST"
            let path: String
            let owner_account_id: String
            let idempotency_key: String
            let body: MessageMutation
        }
        struct Item: Encodable { let execute_at: String; let request: Request }
        struct Batch: Encodable { let requests: [Item] }
        let result: ScheduledBatch = try await jsonRequest("api/v1/schedules/\(urlPathComponent(id))", method: "PUT",
            body: Batch(requests: [Item(execute_at: timestamp, request: Request(
                path: "/api/v1/chats/\(urlPathComponent(chatID.chatID))/messages", owner_account_id: chatID.ownerAccountID,
                idempotency_key: id, body: input))]))
        guard result.id == id, result.requests.count == 1, result.requests[0].request.idempotencyKey == id,
              result.requests[0].request.message == input,
              result.messageChat(sourceAccountID: accountID ?? "") == chatID,
              result.requests[0].executeAt == timestamp else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func cancelSchedule(id: String) async throws {
        try await noContent("api/v1/schedules/\(urlPathComponent(id))", method: "DELETE")
    }





    func chatPhone(chatID: ChatLocator, action: ChatPhoneAction = .load) async throws -> ChatPhone {
        try requireOwnedChat(chatID)
        let path = "api/v1/chats/\(urlPathComponent(chatID.chatID))/phone"
        switch action {
        case .load: return try await get(path)
        case let .connect(input): return try await jsonRequest(path, method: "PUT", body: input)
        case let .configure(connectionID):
            guard ChatPhoneSetup.validConnectionID(connectionID) else { throw BasstokTransportError.invalidResponse }
            return try await jsonRequest(path + "/setup", method: "POST", body: ["connection_id": connectionID])
        case .remove:
            let data = try await request(path, method: "DELETE")
            return try decoder.decode(ChatPhone.self, from: data)
        }
    }


    func chatCalling(chatID: ChatLocator, action: ChatCallingAction = .load) async throws -> ChatCalling {
        try requireOwnedChat(chatID)
        let path = "api/v1/chats/\(urlPathComponent(chatID.chatID))/calling"
        switch action {
        case .load: return try await get(path)
        case let .connect(input): return try await jsonRequest(path, method: "PUT", body: input)
        case .remove:
            let data = try await request(path, method: "DELETE")
            return try decoder.decode(ChatCalling.self, from: data)
        case .reconnect:
            let data = try await request(path + "/reconnect", method: "POST")
            return try decoder.decode(ChatCalling.self, from: data)
        case let .faxReceiving(connectionID, enabled):
            struct Selection: Encodable {
                let connection_id: String
                let enabled: Bool
            }
            return try await jsonRequest(path + "/fax-receiving", method: "PUT",
                body: Selection(connection_id: connectionID, enabled: enabled))
        }
    }

    func phoneCalls() async throws -> [PhoneCall] {
        let data = try await request("api/v1/phone-calls", timeout: 5)
        guard data.count <= 65_536 else { throw BasstokTransportError.payloadTooLarge }
        let calls = try decoder.decode([PhoneCall].self, from: data)
        guard calls.count <= 16 else { throw BasstokTransportError.invalidResponse }
        return calls
    }

    func phoneCall(callID: String) async throws -> PhoneCall {
        let data = try await request("api/v1/phone-calls/\(urlPathComponent(callID))", timeout: 5)
        return try decoder.decode(PhoneCall.self, from: data)
    }

    func phoneCallerBlock(callID: String, blocked: Bool? = nil) async throws -> PhoneCallerBlockState {
        let data = try await request("api/v1/phone-calls/\(urlPathComponent(callID))/caller-block",
            method: blocked.map { $0 ? "PUT" : "DELETE" } ?? "GET", timeout: 10)
        guard data.count <= 1024 else { throw BasstokTransportError.payloadTooLarge }
        return try decoder.decode(PhoneCallerBlockState.self, from: data)
    }


    func phoneCallHistory(before: UInt64? = nil, limit: Int = 50) async throws -> PhoneCallHistoryPage {
        guard (1...100).contains(limit), before.map({ $0 > 0 }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        var fields = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { fields.append(.init(name: "before_sequence", value: String(before))) }
        let data = try await request("api/v1/phone-calls/history", query: fields, timeout: 10)
        guard data.count <= 512 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let page = try decoder.decode(PhoneCallHistoryPage.self, from: data)
        guard page.items.count <= limit, page.items.allSatisfy(\.isValid), Set(page.items.map(\.id)).count == page.items.count,
              page.nextBefore.map({ next in next > 0 && (before.map { next < $0 } ?? true) }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func answerPhoneCall(callID: String, answerID: UUID) async throws -> PhoneCallAnswer {
        try await phoneTicket("api/v1/phone-calls/\(urlPathComponent(callID))/answer",
                              body: ["answer_id": answerID.uuidString.lowercased()])
    }

    func sharedCalling(_ action: SharedCallingAction = .load) async throws -> SharedCallingState {
        let root = "api/v1/shared-calling"
        let data: Data
        switch action {
        case .load: data = try await request(root, timeout: 15, maximumResponseBytes: 32 * 1024)
        case let .connect(lineID, input):
            guard UUID(uuidString: lineID) != nil else { throw BasstokTransportError.invalidResponse }
            data = try await request(root + "/" + lineID, method: "PUT", body: encoder.encode(input),
                contentType: "application/json", timeout: 30, maximumResponseBytes: 32 * 1024)
        case let .remove(lineID), let .reconnect(lineID):
            guard UUID(uuidString: lineID) != nil else { throw BasstokTransportError.invalidResponse }
            if case .remove = action { data = try await request(root + "/" + lineID, method: "DELETE", timeout: 30, maximumResponseBytes: 32 * 1024) }
            else { data = try await request(root + "/" + lineID + "/reconnect", method: "POST", timeout: 30, maximumResponseBytes: 32 * 1024) }
        }
        guard data.count <= 32 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let result = try decoder.decode(SharedCallingState.self, from: data)
        guard result.isValid else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func dialSharedPhoneCall(lineID: String, connectionID: String, number: String, attemptID: UUID,
                             preview: PhoneCallPreview? = nil) async throws -> PhoneCallAnswer {
        guard UUID(uuidString: lineID) != nil, PrivatePhoneLine.connection(connectionID), PhoneCall.validNumber(number)
        else { throw BasstokTransportError.invalidResponse }
        let selected = try await checkedPhoneCallPreview(number: number, selection: .sharedLine(lineID), preview: preview)
        guard selected.route == .sharedLine(lineID, connection: connectionID) else { throw BasstokTransportError.invalidResponse }
        let result = try await previewedPhoneTicket("api/v1/shared-calling/\(lineID)/calls",
            body: ["number": number, "attempt_id": attemptID.uuidString.lowercased()], preview: selected)
        guard result.call.owner == .shared(lineID: lineID), result.call.lineID == nil,
              result.call.remoteAddress == number else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func accountPhoneNumber(_ action: AccountPhoneNumberAction = .load) async throws -> AccountPhoneNumber {
        let path = "api/v1/account/phone-number"
        let data: Data
        switch action {
        case .load: data = try await request(path, timeout: 20)
        case .checkSetup:
            data = try await request(path + "/ensure", method: "POST", body: encoder.encode([String: String]()),
                contentType: "application/json", timeout: 30)
        case let .setUp(token):
            guard token.map(AccountPhoneNumber.validSetupToken) ?? true else { throw BasstokTransportError.invalidResponse }
            struct Setup: Encodable {
                let release_on_expiry = true
                let setup_token: String?
            }
            data = try await request(path + "/ensure", method: "POST", body: encoder.encode(Setup(setup_token: token)),
                contentType: "application/json", timeout: 30)
        case .release:
            data = try await request(path + "/release", method: "POST", body: encoder.encode(["confirm": true]),
                contentType: "application/json", timeout: 30)
        case let .faxDetection(number, enabled):
            struct FaxDetectionChoice: Encodable {
                let number: String
                let enabled: Bool
            }
            guard PhoneCall.validNumber(number) else { throw BasstokTransportError.invalidResponse }
            data = try await request(path + "/fax-detection", method: "PUT",
                body: encoder.encode(FaxDetectionChoice(number: number, enabled: enabled)),
                contentType: "application/json", timeout: 20)
        }
        guard data.count <= 8192 else { throw BasstokTransportError.payloadTooLarge }
        let value: AccountPhoneNumber
        do { value = try decoder.decode(AccountPhoneNumber.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
        if case let .faxDetection(number, enabled) = action,
           value.number != number || value.automaticFaxDetectionEnabled != enabled {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func callingSenderNumbers(fax: Bool = false) async throws -> [String] {
        let data = try await request(fax ? "api/v1/account/fax/senders" : "api/v1/account/calling/senders", timeout: 10)
        guard data.count <= 4096 else { throw BasstokTransportError.payloadTooLarge }
        let numbers = try decoder.decode([String].self, from: data)
        guard numbers.count <= 8, Set(numbers).count == numbers.count, numbers.allSatisfy(PhoneCall.validNumber)
        else { throw BasstokTransportError.invalidResponse }
        return numbers
    }

    func phoneCallingIdentity() async throws -> PhoneCallingIdentity {
        let data = try await request("api/v1/account/calling/identity", timeout: 15)
        guard data.count <= 4096 else { throw BasstokTransportError.payloadTooLarge }
        return try decoder.decode(PhoneCallingIdentity.self, from: data)
    }

    func managedEmail(setup: Bool) async throws -> ManagedEmailState {
        let data = try await request("api/v1/account/managed-email", method: setup ? "POST" : "GET", timeout: 20)
        guard data.count <= 4096 else { throw BasstokTransportError.payloadTooLarge }
        let value = try decoder.decode(ManagedEmailState.self, from: data)
        guard (value.address == nil) == (value.mailboxID == nil),
              value.mailboxID.map(ActivityPush.validReference) ?? true,
              value.address.map({ newMessageEmailAddress($0) == $0 && $0.hasSuffix("@basstok.com") }) ?? true,
              value.address != nil || (!value.canSend && !value.canReceive)
        else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func phoneCallPreview(number: String, selection: PhoneCallSelection = .managed,
                          callerIDChoice: PhoneCallerIDChoice? = nil) async throws -> PhoneCallPreview {
        guard PhoneCall.validNumber(number), selection.isValid,
              callerIDChoice == nil || selection == .managed,
              let origin = baseURL, origin.scheme == "https" else { throw BasstokTransportError.invalidResponse }
        var query = [URLQueryItem(name: "number", value: number)] + selection.query
        if let callerIDChoice { query.append(.init(name: "caller_id", value: callerIDChoice.rawValue)) }
        let (data, response) = try await dataRequest("api/v1/phone-calls/preview", method: "GET", query: query, timeout: 15)
        guard data.count <= 32 * 1024, let delivered = response.url, delivered.scheme == "https",
              delivered.host == origin.host, (delivered.port ?? 443) == (origin.port ?? 443) else {
            throw BasstokTransportError.invalidResponse
        }
        var value = try decoder.decode(PhoneCallPreview.self, from: data)
        value.callerIDChoice = callerIDChoice
        guard value.valid, value.number == number, value.route.selection == selection else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func claimPhoneTrial(number: String) async throws {
        guard PhoneCall.validNumber(number) else { throw BasstokTransportError.invalidResponse }
        let (data, response) = try await dataRequest("api/v1/account/phone-trial/claim", method: "POST",
            body: try encoder.encode(["number": number]), contentType: "application/json", timeout: 15)
        guard (response as? HTTPURLResponse)?.statusCode == 204, data.isEmpty else {
            throw BasstokTransportError.invalidResponse
        }
    }

    private func checkedPhoneCallPreview(number: String, selection: PhoneCallSelection = .managed,
                                         preview: PhoneCallPreview?) async throws -> PhoneCallPreview {
        let selected: PhoneCallPreview
        if let preview { selected = preview }
        else { selected = try await phoneCallPreview(number: number, selection: selection) }
        guard selected.valid, selected.number == number, selected.route.selection == selection, selected.available else { throw BasstokTransportError.invalidResponse }
        return selected
    }

    private func previewedPhoneTicket(_ path: String, body: [String: String], preview: PhoneCallPreview) async throws -> PhoneCallAnswer {
        var body = body
        body["preview_id"] = preview.previewID
        let answer = try await phoneTicket(path, body: body)
        guard answer.call.outgoingIdentity == preview.outgoingIdentity else { throw BasstokTransportError.invalidResponse }
        return answer
    }

    func dialManagedPhoneCall(number: String, attemptID: UUID, preview: PhoneCallPreview? = nil) async throws -> PhoneCallAnswer {
        guard PhoneCall.validNumber(number) else { throw BasstokTransportError.invalidResponse }
        let selected = try await checkedPhoneCallPreview(number: number, preview: preview)
        var body = ["number": number, "attempt_id": attemptID.uuidString.lowercased()]
        if let choice = selected.callerIDChoice { body["caller_id"] = choice.rawValue }
        return try await previewedPhoneTicket("api/v1/phone-calls", body: body, preview: selected)
    }

    func dialPrivatePhoneCall(lineID: String, connectionID: String, number: String, attemptID: UUID,
                              preview: PhoneCallPreview? = nil) async throws -> PhoneCallAnswer {
        guard UUID(uuidString: lineID) != nil, PrivatePhoneLine.connection(connectionID), PhoneCall.validNumber(number) else {
            throw BasstokTransportError.invalidResponse
        }
        let selected = try await checkedPhoneCallPreview(number: number, selection: .privateLine(lineID), preview: preview)
        guard selected.route == .privateLine(lineID, connection: connectionID) else { throw BasstokTransportError.invalidResponse }
        let value = try await previewedPhoneTicket("api/v1/phone-lines/\(lineID)/calls",
            body: ["connection_id": connectionID, "number": number, "attempt_id": attemptID.uuidString.lowercased()], preview: selected)
        guard value.call.owner.isPersonal, value.call.lineID == lineID, value.call.remoteAddress == number else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func requestPhone(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                      idempotencyKey: String? = nil, timeout: TimeInterval = 10,
                      maximumBytes: Int = 8 * 1024 * 1024) async throws -> Data {
        let roots = ["api/v1/phone-lines", "api/v1/phone-texts", "api/v1/phone-faxes"]
        guard roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !path.contains(".."), !path.contains("?"), !path.contains("#"),
              ["GET", "POST", "PUT"].contains(method), (1...24 * 1024 * 1024).contains(maximumBytes),
              timeout > 0, timeout <= 22 * 60 else { throw BasstokTransportError.invalidResponse }
        var headers: [String: String] = [:]
        if let idempotencyKey {
            guard UUID(uuidString: idempotencyKey) != nil, idempotencyKey == idempotencyKey.lowercased() else {
                throw BasstokTransportError.invalidResponse
            }
            headers["Idempotency-Key"] = idempotencyKey
        }
        let data = try await request(path, method: method, query: query, body: body,
            contentType: body == nil ? nil : "application/json", headers: headers, timeout: timeout)
        guard data.count <= maximumBytes else { throw BasstokTransportError.payloadTooLarge }
        return data
    }

    private func phoneTicket(_ path: String, body: [String: String]) async throws -> PhoneCallAnswer {
        guard let origin = baseURL, origin.scheme == "https" else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        let encoded = try encoder.encode(body)
        let (data, response) = try await dataRequest(path,
            method: "POST", body: encoded, contentType: "application/json", timeout: 10)
        guard let deliveredURL = response.url, deliveredURL.scheme == "https",
              deliveredURL.host == origin.host, (deliveredURL.port ?? 443) == (origin.port ?? 443) else {
            throw BasstokTransportError.invalidResponse
        }
        do { return try decoder.decode(PhoneCallAnswer.self, from: data) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func leavePhoneCall(callID: String) async throws -> PhoneCall {
        let data = try await request("api/v1/phone-calls/\(urlPathComponent(callID))/leave", method: "POST", timeout: 5)
        return try decoder.decode(PhoneCall.self, from: data)
    }

    func sendSMS(chatID: ChatLocator, id: String, input: SMSInput) async throws -> Message {
        try requireOwnedChat(chatID)
        guard SMSInput.validRequestID(id), input.isValid else { throw BasstokTransportError.invalidResponse }
        let value: Message = try await jsonRequest("api/v1/chats/\(urlPathComponent(chatID.chatID))/sms",
            method: "POST", body: input, headers: ["Idempotency-Key": id])
        guard input.matches(value) else { throw BasstokTransportError.invalidResponse }
        return value
    }

    func managedSMS() async throws -> ManagedSMSState {
        let value: ManagedSMSState = try await get("api/v1/account/sms")
        guard value.isValid else { throw BasstokTransportError.invalidResponse }
        return value
    }


    func sendCallingText(chatID: ChatLocator, id: String, input: SIPMessageInput) async throws -> Message {
        try requireOwnedChat(chatID)
        guard UUID(uuidString: id) != nil, input.isValid else { throw BasstokTransportError.invalidResponse }
        let value: Message = try await jsonRequest("api/v1/chats/\(urlPathComponent(chatID.chatID))/calling/messages",
            method: "POST", body: input, headers: ["Idempotency-Key": id])
        guard value.sip?.direction == .outgoing else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }


    func sendFax(chatID: ChatLocator, id: String, input: FaxSendInput) async throws -> Message {
        try requireOwnedChat(chatID)
        guard UUID(uuidString: id)?.uuidString.lowercased() == id, input.isValid else {
            throw BasstokTransportError.invalidResponse
        }
        let documentEncoder = JSONEncoder()
        documentEncoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try documentEncoder.encode(input)
        guard body.count <= FaxSendInput.maximumBodyBytes else { throw BasstokTransportError.payloadTooLarge }
        let data = try await request("api/v1/chats/\(urlPathComponent(chatID.chatID))/calling/faxes",
            method: "POST", body: body, contentType: "application/json",
            headers: ["Idempotency-Key": id], timeout: 22 * 60)
        guard data.count <= 65_536,
              let value = try? decoder.decode(Message.self, from: data),
              let fax = value.fax, fax.direction == .outgoing, fax.pages == input.pages.count,
              fax.to == input.recipient || (input.connectionID != nil && PhoneCall.validNumber(input.recipient) &&
                  fax.to.hasPrefix("sip:\(input.recipient)@")) else {
            throw BasstokTransportError.invalidResponse
        }
        return value
    }

    func createChat(id: String, participantIDs: [String], title: String?) async throws -> Chat {
        let chat: Chat = try await jsonRequest(
            "api/v1/chats",
            method: "POST",
            body: ChatMutation(participantIDs: participantIDs, title: title),
            headers: ["Idempotency-Key": id]
        )
        let returnedParticipantIDs = chat.participants.map(\.member.memberID)
        guard chat.form.isLive, chat.ownerAccountID == accountID,
              chat.participants.allSatisfy({ $0.member.accountID == accountID }),
              !chat.chatID.isEmpty,
              chat.chatID != "index",
              chat.chatID.utf8.count <= 256,
              returnedParticipantIDs.count == participantIDs.count,
              Set(returnedParticipantIDs).count == returnedParticipantIDs.count,
              returnedParticipantIDs.sorted() == participantIDs.sorted(),
              chat.title == title
        else { throw BasstokTransportError.invalidResponse }
        return chat
    }

    func uploadMailboxAsset(id: String, name: String, mediaType: String, data: Data, mailbox: Mailbox) async throws -> Asset {
        try requireCurrentAuthorizationContext()
        guard mailbox.isValid, mailbox.owner.accountID == accountID, !data.isEmpty, data.count <= 8 * 1024 * 1024 else {
            throw BasstokTransportError.invalidResponse
        }
        let response = try await request("api/v1/assets", method: "POST", query: [
            .init(name: "mailbox_id", value: mailbox.id), .init(name: "name", value: name), .init(name: "media_type", value: mediaType)
        ], body: data, contentType: "application/octet-stream", headers: ["Idempotency-Key": id])
        let asset = try decoder.decode(Asset.self, from: response)
        guard ActivityPush.validReference(asset.id), asset.name == name, asset.mediaType == mediaType,
              asset.size == UInt64(data.count), asset.sha256 == SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
        else { throw BasstokTransportError.invalidResponse }
        return asset
    }

    func uploadChatAsset(
        id: String,
        name: String,
        mediaType: String,
        data: Data,
        chatID: ChatLocator
    ) async throws -> Asset {
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let query = [
            URLQueryItem(name: "chat_id", value: chatID.chatID),
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "media_type", value: mediaType),
        ]
        let response = try await request(
            "api/v1/assets",
            method: "POST",
            query: ownerQuery(chatID) + query,
            body: data,
            contentType: "application/octet-stream",
            headers: ["Idempotency-Key": id]
        )
        return try decoder.decode(Asset.self, from: response)
    }

    func chatAssets(chatID: ChatLocator, cursor: String? = nil) async throws -> ChatAssetPage {
        if let cursor, cursor.isEmpty || cursor.utf8.count > 4096 {
            throw BasstokTransportError.invalidResponse
        }
        var query = ownerQuery(chatID) + [URLQueryItem(name: "limit", value: "50")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let page: ChatAssetPage = try await get("api/v1/chats/\(urlPathComponent(chatID.chatID))/assets", query: query)
        if let cursor, page.nextCursor == cursor { throw BasstokTransportError.invalidResponse }
        return page
    }

    func publishChatAsset(sourceID: String, chatID: ChatLocator, publicationID: String) async throws -> Asset {
        try await jsonRequest("api/v1/chats/\(urlPathComponent(chatID.chatID))/assets", method: "POST",
            query: ownerQuery(chatID), body: ["source_asset_id": sourceID],
            headers: ["Idempotency-Key": publicationID])
    }

    func removeChatAsset(id: String, chatID: ChatLocator) async throws {
        let (_, response) = try await dataRequest(
            "api/v1/chats/\(urlPathComponent(chatID.chatID))/assets/\(urlPathComponent(id))",
            method: "DELETE", query: ownerQuery(chatID)
        )
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func uploadCommentAsset(
        id: String,
        name: String,
        mediaType: String,
        data: Data,
        destination: StoryDestination
    ) async throws -> Asset {
        try requireContentReadContext(destination)
        guard data.count <= 8 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        let query = [
            URLQueryItem(name: "content_id", value: destination.contentID),
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "media_type", value: mediaType),
        ]
        let response = try await request(
            "api/v1/assets",
            method: "POST",
            query: query,
            body: data,
            contentType: "application/octet-stream",
            headers: ["Idempotency-Key": id]
        )
        return try decoder.decode(Asset.self, from: response)
    }

    private func assetReadQuery(ownerAccountID: String?, messageSource: MessageAssetSource?) throws -> [URLQueryItem] {
        if publicReadOnly {
            guard messageSource == nil, ownerAccountID == nil || ownerAccountID == accountID else {
                throw BasstokTransportError.invalidResponse
            }
            return []
        }
        var query = ownerAccountID.map { [URLQueryItem(name: "owner_account_id", value: $0)] } ?? []
        if let source = messageSource {
            guard !source.chatID.chatID.isEmpty, source.chatID.chatID.utf8.count <= 256,
                  !source.messageID.isEmpty, source.messageID.utf8.count <= 256,
                  !source.chatID.ownerAccountID.isEmpty,
                  ownerAccountID == nil || ownerAccountID == source.chatID.ownerAccountID else {
                throw BasstokTransportError.invalidResponse
            }
            query = ownerQuery(source.chatID) + [URLQueryItem(name: "chat_id", value: source.chatID.chatID),
                URLQueryItem(name: "message_id", value: source.messageID)]
        }
        return query
    }

    func asset(id: String, ownerAccountID: String? = nil,
               messageSource: MessageAssetSource? = nil,
               maximumResponseBytes: Int = 32 * 1024 * 1024) async throws -> (Data, URLResponse) {
        guard (1...32 * 1024 * 1024).contains(maximumResponseBytes) else { throw BasstokTransportError.invalidResponse }
        return try await dataRequest("api/v1/assets/\(urlPathComponent(id))",
            query: assetReadQuery(ownerAccountID: ownerAccountID, messageSource: messageSource),
            maximumResponseBytes: maximumResponseBytes)
    }

    func assetMetadata(id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil) async throws -> Asset {
        // The wire Asset includes up to 4,096 integrity chunk hashes even
        // when this client's presentation model does not retain them.
        let bytes = try await request(
            "api/v1/assets/\(urlPathComponent(id))",
            query: assetReadQuery(ownerAccountID: ownerAccountID, messageSource: messageSource) + [
                URLQueryItem(name: "metadata", value: "1"),
            ], maximumResponseBytes: 512 * 1024
        )
        do { return try decoder.decode(Asset.self, from: bytes) }
        catch { throw BasstokTransportError.invalidResponse }
    }

    func assetRange(id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil,
                    offset: UInt64, length: Int) async throws -> Data {
        guard (1...32 * 1024 * 1024).contains(length) else { throw BasstokTransportError.invalidResponse }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(length) - 1)
        guard !overflow else { throw BasstokTransportError.invalidResponse }
        return try await request(
            "api/v1/assets/\(urlPathComponent(id))",
            query: assetReadQuery(ownerAccountID: ownerAccountID, messageSource: messageSource),
            headers: ["Range": "bytes=\(offset)-\(end)"],
            timeout: 60, maximumResponseBytes: length
        )
    }

    func uploadFileAsset(
        id: String,
        name: String,
        mediaType: String,
        fileURL: URL,
        contentID: String? = nil,
        chatID: ChatLocator? = nil,
        mailboxID: String? = nil,
        attachToParent: Bool = false,
        expected: AssetFileExpectation? = nil
    ) async throws -> Asset {
        guard [contentID, chatID?.chatID, mailboxID].compactMap({ $0 }).count <= 1 else {
            throw BasstokTransportError.invalidResponse
        }
        try requireCurrentAuthorizationContext()
        try Task.checkCancellation()
        guard fileURL.isFileURL else { throw BasstokTransportError.invalidResponse }
        let descriptor = open(fileURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw BasstokTransportError.invalidResponse
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var stamp = stat()
        guard fstat(descriptor, &stamp) == 0, stamp.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              stamp.st_nlink == 1, stamp.st_size > 0 else { throw BasstokTransportError.invalidResponse }
        let size = UInt64(stamp.st_size)
        guard size <= 64 * 1024 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let requested = Int(min(remaining, 4 * 1024 * 1024))
            guard let bytes = try handle.read(upToCount: requested), bytes.count == requested else {
                throw BasstokTransportError.invalidResponse
            }
            hash.update(data: bytes)
            remaining -= UInt64(bytes.count)
        }
        guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw BasstokTransportError.invalidResponse }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        try Self.checkUploadFile(descriptor, stamp: stamp)
        if let expected {
            guard size == expected.size && digest == expected.sha256 else { throw BasstokTransportError.invalidResponse }
        }
        let progress: AssetUploadProgress = try await jsonRequest(
            "api/v1/assets/uploads",
            method: "POST", query: chatID.map(ownerQuery) ?? [],
            body: AssetUploadMutation(
                name: name,
                mediaType: mediaType,
                size: size,
                sha256: digest,
                contentID: contentID,
                chatID: chatID?.chatID,
                mailboxID: mailboxID,
                attachToParent: attachToParent
            ),
            headers: ["Idempotency-Key": id]
        )
        let validated = try validateAssetUploadProgress(
            progress,
            expectedSize: size
        )
        if !validated.completed {
            for part in 1 ... validated.partCount
                where !validated.uploadedParts.contains(part)
            {
                try Task.checkCancellation()
                try Self.checkUploadFile(descriptor, stamp: stamp)
                let offset = UInt64(part - 1) * validated.partSize
                try handle.seek(toOffset: offset)
                let expected = Int(min(validated.partSize, size - offset))
                guard let bytes = try handle.read(upToCount: expected),
                      bytes.count == expected
                else { throw BasstokTransportError.invalidResponse }
                _ = try await request(
                    "api/v1/assets/uploads/\(urlPathComponent(validated.uploadID))/parts/\(part)",
                    method: "PUT", query: chatID.map(ownerQuery) ?? [],
                    body: bytes,
                    contentType: "application/octet-stream",
                    timeout: 120
                )
            }
        }
        try Task.checkCancellation()
        try Self.checkUploadFile(descriptor, stamp: stamp)
        let response = try await request(
            "api/v1/assets/uploads/\(urlPathComponent(validated.uploadID))/complete",
            method: "POST", query: chatID.map(ownerQuery) ?? [],
            timeout: 120
        )
        let asset = try decoder.decode(Asset.self, from: response)
        try Self.checkUploadFile(descriptor, stamp: stamp)
        guard asset.id == validated.assetID, asset.name == name, asset.mediaType == mediaType,
              asset.size == size, asset.sha256 == digest else {
            throw BasstokTransportError.invalidResponse
        }
        return asset
    }

    private static func checkUploadFile(_ descriptor: Int32, stamp: stat) throws {
        var current = stat()
        guard fstat(descriptor, &current) == 0, current.st_dev == stamp.st_dev,
              current.st_ino == stamp.st_ino, current.st_nlink == 1, current.st_size == stamp.st_size,
              current.st_mtimespec.tv_sec == stamp.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == stamp.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == stamp.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == stamp.st_ctimespec.tv_nsec else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func abortFileAssetUpload(id: String) async throws {
        try await noContent(
            "api/v1/assets/uploads/\(urlPathComponent(id))", method: "DELETE"
        )
    }

    func calls() async throws -> [BasstokCall] {
        try await get("api/v1/calls")
    }

    func callHistory(cursor: String? = nil, limit: Int = 50) async throws -> CallHistoryPage {
        guard (1...100).contains(limit), cursor == nil || cursor?.isEmpty == false else {
            throw BasstokTransportError.invalidResponse
        }
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let bytes = try await request("api/v1/calls/history", query: query, timeout: 10, maximumResponseBytes: 2 * 1024 * 1024)
        let page = try decoder.decode(CallHistoryPage.self, from: bytes)
        guard page.items.count <= limit, page.items.allSatisfy(\.isValid),
              Set(page.items.map(\.id)).count == page.items.count,
              page.nextCursor == nil || (page.nextCursor?.isEmpty == false && page.nextCursor != cursor) else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    func startCall(invitation: CallInvitation, media: CallMedia, outboundKbps: UInt32) async throws -> BasstokCall {
        guard invitation.isValid(for: media) else {
            throw BasstokTransportError.invalidResponse
        }
        return try await jsonRequest(
            "api/v1/calls", method: "POST",
            body: StartCallMutation(id: invitation.id, participants: invitation.participants,
                                    media: media, outboundKbps: outboundKbps)
        )
    }

    func call(id: String, ownerAccountID: String) async throws -> BasstokCall {
        try await get("api/v1/calls/\(urlPathComponent(id))", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID)])
    }

    func callIce(_ target: CallLocator, endpointID: String) async throws -> CallIceConfiguration {
        guard target.isValid, CallParticipant.validEndpointID(endpointID) else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/calls/\(urlPathComponent(target.callID))/ice-servers",
            query: [.init(name: "owner_account_id", value: target.ownerAccountID),
                    .init(name: "endpoint_id", value: endpointID)],
            headers: ["Cache-Control": "no-store"], timeout: 5, maximumResponseBytes: 2048)
        let configuration = try decoder.decode(CallIceConfiguration.self, from: data)
        guard configuration.isValid else { throw BasstokTransportError.invalidResponse }
        return configuration
    }

    func observeCallMedia(_ target: CallLocator, endpointID: String, peerID: String) async throws {
        guard target.isValid, CallParticipant.validEndpointID(endpointID),
              CallParticipant.validEndpointID(peerID), endpointID != peerID else {
            throw BasstokTransportError.invalidResponse
        }
        let data = try JSONEncoder().encode(["endpoint_id": endpointID, "peer_endpoint_id": peerID])
        _ = try await request("api/v1/calls/\(urlPathComponent(target.callID))/media", method: "POST",
            query: [.init(name: "owner_account_id", value: target.ownerAccountID)], body: data,
            contentType: "application/json", timeout: 5, maximumResponseBytes: 2048)
    }

    func callRecordings(_ target: CallLocator) async throws -> CallRecordingPage {
        guard target.isValid else { throw BasstokTransportError.invalidResponse }
        let data = try await request("api/v1/calls/\(urlPathComponent(target.callID))/recordings",
            query: [.init(name: "owner_account_id", value: target.ownerAccountID)],
            timeout: 15, maximumResponseBytes: 2 * 1024 * 1024)
        let page = try decoder.decode(CallRecordingPage.self, from: data)
        guard page.items.count <= 8, Set(page.items.map(\.participant)).count == page.items.count,
              Set(page.items.map(\.id)).count == page.items.count else { throw BasstokTransportError.invalidResponse }
        return page
    }

    func joinCall(id: String, ownerAccountID: String, expectedEndpointID: String?, outboundKbps: UInt32) async throws -> BasstokCall {
        try await jsonRequest(
            "api/v1/calls/\(urlPathComponent(id))/participants/me",
            method: "PUT", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID)],
            body: JoinCallMutation(outboundKbps: outboundKbps, expectedEndpointID: expectedEndpointID)
        )
    }

    func leaveCall(id: String, ownerAccountID: String, endpoint: CallEndpointDeparture) async throws {
        let selection: URLQueryItem
        switch endpoint {
        case .unjoined: selection = .init(name: "endpoint_state", value: "unjoined")
        case let .endpoint(id): selection = .init(name: "endpoint_id", value: id)
        }
        try await noContent(
            "api/v1/calls/\(urlPathComponent(id))/participants/me",
            method: "DELETE", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID), selection]
        )
    }

    func sendCallSignal(callID: String, ownerAccountID: String, mutation: CallSignalMutation) async throws -> BasstokCall {
        try await jsonRequest(
            "api/v1/calls/\(urlPathComponent(callID))/signals",
            method: "POST", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID)], body: mutation
        )
    }

    func setCallRecordingConsent(id: String, ownerAccountID: String, endpointID: String, accepted: Bool) async throws -> BasstokCall {
        try await jsonRequest(
            "api/v1/calls/\(urlPathComponent(id))/recording-consent",
            method: "PUT", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID)],
            body: CallRecordingConsentMutation(accepted: accepted, endpointID: endpointID)
        )
    }

    func uploadCallRecording(_ recording: PendingCallRecording, admitted: @escaping @Sendable () async throws -> Void) async throws -> Asset {
        try await admitted()
        let target = recording.target
        let asset = recording.declaration
        guard asset.name == target.name, asset.mediaType == target.mediaType, asset.size > 0 else {
            throw BasstokTransportError.invalidResponse
        }
        let path = "api/v1/calls/\(urlPathComponent(target.call.callID))/recordings/\(urlPathComponent(asset.id))"
        let admission = try await beginCallRecordingUpload(path: path, ownerAccountID: target.call.ownerAccountID, asset: asset)
        try await admitted()
        let grant: CallRecordingUpload
        switch admission {
        case let .completed(result): return result
        case let .upload(value): grant = value
        }
        guard recording.fileURL.isFileURL else { throw BasstokTransportError.invalidResponse }
        let attributes = try FileManager.default.attributesOfItem(atPath: recording.fileURL.path)
        guard grant.assetID == asset.id, grant.partSize > 0,
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.uint64Value == asset.size else {
            throw BasstokTransportError.invalidResponse
        }
        try await uploadDirectMultipart(
            fileURL: recording.fileURL, grant: grant, expectedSize: asset.size, admitted: admitted
        )
        try await admitted()
        let (data, response) = try await dataRequest(
            "\(path)/complete", method: "POST", query: [URLQueryItem(name: "owner_account_id", value: target.call.ownerAccountID)],
            body: encoder.encode(asset), contentType: "application/json"
        )
        try await admitted()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw BasstokTransportError.invalidResponse
        }
        return try completedCallRecording(data, expected: asset)
    }

    private enum CallRecordingUploadAdmission {
        case completed(Asset)
        case upload(CallRecordingUpload)
    }

    private func beginCallRecordingUpload(path: String, ownerAccountID: String, asset: CallRecordingDeclaration) async throws -> CallRecordingUploadAdmission {
        let (data, response) = try await dataRequest(
            path, method: "POST", query: [URLQueryItem(name: "owner_account_id", value: ownerAccountID)],
            body: encoder.encode(asset), contentType: "application/json"
        )
        try requireCurrentAuthorizationContext()
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            return .completed(try completedCallRecording(data, expected: asset))
        case 201:
            guard let grant = try? decoder.decode(CallRecordingUpload.self, from: data) else {
                throw BasstokTransportError.invalidResponse
            }
            return .upload(grant)
        default:
            throw BasstokTransportError.invalidResponse
        }
    }

    private func completedCallRecording(_ data: Data, expected: CallRecordingDeclaration) throws -> Asset {
        try requireCurrentAuthorizationContext()
        guard let result = try? decoder.decode(Asset.self, from: data),
              result.id == expected.id, result.name == expected.name,
              result.size == expected.size, result.mediaType == expected.mediaType,
              result.sha256 == expected.sha256 else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func notifications(offset: UInt64 = 0, limit: Int = 50) async throws -> ResourcePage<BasstokNotification> {
        try requireCurrentAuthorizationContext()
        let page: ResourcePage<BasstokNotification> = try await get("api/v1/notifications", query: pageQuery(offset: offset, limit: limit))
        guard !LinkedWebsiteAvailability.enabled else { return page }
        return .init(items: page.items.filter { $0.kind != .linkedWebsite }, nextOffset: page.nextOffset)
    }

    func notificationUnreadCounts() async throws -> NotificationUnreadCounts {
        try requireCurrentAuthorizationContext()
        return try await get("api/v1/notifications/unread-counts")
    }

    func notification(id: String) async throws -> NotificationReference {
        try requireCurrentAuthorizationContext()
        guard ActivityPush.validReference(id) else { throw BasstokTransportError.invalidResponse }
        return try decoder.decode(NotificationReference.self,
            from: await request("api/v1/notifications/\(Self.pathSegment(id))", timeout: 5))
    }

    func notificationPreferences() async throws -> NotificationPreferences {
        try requireCurrentAuthorizationContext()
        return try await get("api/v1/member-access/notification-preferences")
    }

    func setNotificationPreferences(_ value: NotificationPreferences) async throws -> NotificationPreferences {
        try await jsonNoContent("api/v1/member-access/notification-preferences", method: "PUT", body: value)
        return value
    }

    func notificationMessage(chatID: ChatLocator, messageID: String) async throws -> Message {
        try requireCurrentAuthorizationContext()
        return try await get("api/v1/chats/\(Self.pathSegment(chatID.chatID))/messages/\(Self.pathSegment(messageID))", query: ownerQuery(chatID))
    }

    func notificationChat(id: ChatLocator) async throws -> Chat {
        try requireCurrentAuthorizationContext()
        return try await chat(id: id)
    }

    func foregroundEvents(
        scope: ForegroundEventScope,
        cursor: String? = nil
    ) throws -> AsyncThrowingStream<ForegroundSignal, Error> {
        var query: [URLQueryItem]
        switch scope {
        case let .content(destination):
            query = [URLQueryItem(name: "content_id", value: destination.contentID)]
        case let .chat(chatID):
            query = ownerQuery(chatID) + [URLQueryItem(name: "chat_id", value: chatID.chatID)]
        case let .member(memberID):
            query = [URLQueryItem(name: "member_id", value: memberID)]
        }
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let request = try makeRequest(
            "api/v1/events",
            query: query,
            timeout: 60 * 60,
            accept: "text/event-stream"
        )
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request, delegate: BasstokPlatformRedirects.shared)
                    guard let http = response as? HTTPURLResponse else {
                        throw BasstokTransportError.invalidResponse
                    }
                    guard (200 ..< 300).contains(http.statusCode) else {
                        throw BasstokAPIError(
                            status: http.statusCode,
                            code: http.statusCode == 401 ? "invalid_session" :
                                http.statusCode == 403 ? "access_denied" : "event_stream_failed",
                            message: localized("Live updates aren’t available right now."),
                            retryable: http.statusCode >= 500,
                            retryAfter: nil
                        )
                    }
                    var decoder = ServerSentEventDecoder()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        if let signal = try decoder.consume(line) { continuation.yield(signal) }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func markNotificationRead(id: String) async throws {
        try await noContent(
            "api/v1/notifications/\(urlPathComponent(id))",
            method: "PUT"
        )
    }

    func dismissNotification(id: String) async throws {
        try await noContent(
            "api/v1/notifications/\(urlPathComponent(id))",
            method: "DELETE"
        )
    }

    func registerPush(id: String, token: String, purpose: String = "activity", updatesBadge: Bool = false) async throws {
        guard PushPurpose(rawValue: purpose) != nil else { throw BasstokTransportError.invalidResponse }
        guard !updatesBadge || purpose == "activity" else { throw BasstokTransportError.invalidResponse }
        guard UUID(uuidString: id) != nil, !token.isEmpty, token.utf8.count <= 512,
              token.utf8.count.isMultiple(of: 2),
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw BasstokTransportError.invalidResponse }
        _ = try await request(
            "api/v1/push-registrations/\(urlPathComponent(id))",
            method: "PUT",
            body: encoder.encode(PushRegistrationMutation(platform: "Ios", token: token, purpose: purpose, updatesBadge: updatesBadge)),
            contentType: "application/json", timeout: 5
        )
    }

    func hasPhonePushRegistration(_ id: String) async throws -> Bool {
        try await hasPushRegistration(id, purpose: .phone_call)
    }

    func hasNativeCallPushRegistration(_ id: String) async throws -> Bool {
        try await hasPushRegistration(id, purpose: .native_call)
    }

    private func hasPushRegistration(_ id: String, purpose: PushPurpose) async throws -> Bool {
        struct Registration: Decodable { let id: String; let platform: String; let purpose: String }
        struct Page: Decodable { let items: [Registration] }
        let data = try await request("api/v1/push-registrations", query: [URLQueryItem(name: "limit", value: "32")], timeout: 5)
        let page = try JSONDecoder().decode(Page.self, from: data)
        guard page.items.count <= 32 else { throw BasstokTransportError.invalidResponse }
        return page.items.contains { $0.id == id && $0.platform == "Ios" && $0.purpose == purpose.rawValue }
    }

    func deletePushRegistration(id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw BasstokTransportError.invalidResponse }
        _ = try await request("api/v1/push-registrations/\(Self.pathSegment(id))", method: "DELETE", timeout: 5)
    }

    private func get<Response: Decodable>(
        _ path: String,
        query: [URLQueryItem] = [],
        authenticated: Bool = true,
        baseURL: URL? = nil
    ) async throws -> Response {
        let response = try await request(
            path,
            query: query,
            authenticated: authenticated,
            timeout: publicReadOnly ? 5 : 30,
            baseURL: baseURL,
            maximumResponseBytes: publicReadOnly ? 8 * 1024 * 1024 : nil
        )
        do {
            return try decoder.decode(Response.self, from: response)
        } catch {
            throw BasstokTransportError.invalidResponse
        }
    }

    private func jsonRequest<Body: Encodable, Response: Decodable>(
        _ path: String,
        method: String,
        query: [URLQueryItem] = [],
        body: Body,
        authenticated: Bool = true,
        headers: [String: String] = [:],
        timeout: TimeInterval = 30,
        baseURL: URL? = nil
    ) async throws -> Response {
        let data = try encoder.encode(body)
        let response = try await request(
            path,
            method: method,
            query: query,
            body: data,
            contentType: "application/json",
            authenticated: authenticated,
            headers: headers,
            timeout: timeout,
            baseURL: baseURL
        )
        do {
            return try decoder.decode(Response.self, from: response)
        } catch {
            throw BasstokTransportError.invalidResponse
        }
    }

    private func noContent(
        _ path: String,
        method: String,
        query: [URLQueryItem] = []
    ) async throws {
        _ = try await request(path, method: method, query: query)
    }

    private func jsonNoContent<Body: Encodable>(
        _ path: String,
        method: String,
        query: [URLQueryItem] = [],
        body: Body
    ) async throws {
        _ = try await request(
            path,
            method: method,
            query: query,
            body: try encoder.encode(body),
            contentType: "application/json"
        )
    }

    private func request(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        authenticated: Bool = true,
        headers: [String: String] = [:],
        timeout: TimeInterval = 30,
        baseURL: URL? = nil,
        maximumResponseBytes: Int? = nil
    ) async throws -> Data {
        let (data, _) = try await dataRequest(
            path,
            method: method,
            query: query,
            body: body,
            contentType: contentType,
            authenticated: authenticated,
            headers: headers,
            timeout: timeout,
            baseURL: baseURL,
            maximumResponseBytes: maximumResponseBytes
        )
        return data
    }

    private func dataRequest(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        authenticated: Bool = true,
        headers: [String: String] = [:],
        timeout: TimeInterval = 30,
        baseURL: URL? = nil,
        maximumResponseBytes: Int? = nil,
        allowCookies: Bool = true,
        delegate: (any URLSessionTaskDelegate)? = nil
    ) async throws -> (Data, URLResponse) {
        var request = try makeRequest(
            path,
            method: method,
            query: query,
            body: body,
            contentType: contentType,
            authenticated: authenticated,
            headers: headers,
            timeout: timeout,
            baseURL: baseURL
        )
        if !allowCookies { request.httpShouldHandleCookies = false }
        let requestDelegate: (any URLSessionTaskDelegate)? = delegate ??
            (session === Self.credentialFreeSession ? nil : BasstokPlatformRedirects.shared)
        let data: Data
        let response: URLResponse
        let chatPreference = path.hasPrefix("api/v1/chats/") && path.hasSuffix("/notification-preference")
        let phoneHistory = method == "GET" && (["api/v1/phone-texts", "api/v1/phone-faxes"].contains(path) ||
            path.hasPrefix("api/v1/phone-lines/") && (path.hasSuffix("/texts") || path.hasSuffix("/faxes")))
        let contacts = path == "api/v1/member-access/contacts"
        let contactDirectory = ["api/v1/member-access/contact-directory", "api/v1/member-access/contact-activity", "api/v1/member-access/contact-visibility", "api/v1/member-access/contact-name", "api/v1/member-access/saved-contacts"].contains(path) || path.hasPrefix("api/v1/member-access/saved-contacts/") || path == "api/v1/member-access/contact-lists" || path.hasPrefix("api/v1/member-access/contact-lists/")
        let emailUnsubscribe = path.hasPrefix("api/v1/mailbox/emails/") && path.hasSuffix("/unsubscribe")
        let phonePreview = path == "api/v1/phone-calls/preview"
        let recordingUpload = path.hasPrefix("api/v1/calls/") && path.contains("/recordings/")
        if maximumResponseBytes != nil || phonePreview || phoneHistory || contacts || contactDirectory || chatPreference || recordingUpload || path == "api/v1/mailbox" || path.hasPrefix("api/v1/mailbox/") ||
            path == "api/v1/account/invitations" || path.hasPrefix("api/v1/account/invitations/") {
            let limit: Int
            if let maximumResponseBytes { limit = maximumResponseBytes }
            else if phonePreview || path.hasPrefix("api/v1/account/invitations") { limit = 32 * 1024 }
            else if contactDirectory { limit = 512 * 1024 }
            else if phoneHistory { limit = path.hasSuffix("faxes") ? 512 * 1024 : 8 * 1024 * 1024 }
            else if contacts || recordingUpload { limit = 8 * 1024 * 1024 }
            else if chatPreference || emailUnsubscribe { limit = 8192 }
            else if path == "api/v1/mailbox/email-summaries" { limit = 2 * 1024 * 1024 }
            else if path == "api/v1/mailbox/emails" { limit = 96 * 1024 * 1024 }
            else if path.hasPrefix("api/v1/mailbox/emails/") || path == "api/v1/mailbox/send" { limit = 32 * 1024 * 1024 }
            else { limit = 128 * 1024 }
            guard limit > 0 else { throw BasstokTransportError.invalidResponse }
            let (bytes, received) = try await session.bytes(for: request, delegate: requestDelegate)
            response = received
            let transfer = bytes.task
            defer { transfer.cancel() }
            let success = (received as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
            if success, received.expectedContentLength > Int64(limit) { throw BasstokTransportError.payloadTooLarge }
            data = try await withTaskCancellationHandler {
                var result = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    if !success, result.count == 8192 { break }
                    guard result.count < (success ? limit : 8192) else { throw BasstokTransportError.payloadTooLarge }
                    result.append(byte)
                }
                return result
            } onCancel: { transfer.cancel() }
        } else {
            (data, response) = try await session.data(for: request, delegate: requestDelegate)
        }
        guard let http = response as? HTTPURLResponse else {
            throw BasstokTransportError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let payload = try? decoder.decode(APIErrorEnvelope.self, from: data)
            throw BasstokAPIError(
                status: http.statusCode,
                code: payload?.error.code ?? "request_failed",
                message: localized(payload?.error.message ?? "The request could not be completed."),
                retryable: payload?.error.retryable ?? false,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            )
        }
        return (data, response)
    }

    static func sha256(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var digest = SHA256()
        while let bytes = try handle.read(upToCount: 4 * 1024 * 1024), !bytes.isEmpty {
            digest.update(data: bytes)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func uploadDirectMultipart(
        fileURL: URL, grant: CallRecordingUpload, expectedSize: UInt64,
        admitted: @escaping @Sendable () async throws -> Void
    ) async throws {
        switch grant.method {
        case .dynamic:
            try await uploadDynamicMultipart(
                fileURL: fileURL, grant: grant, expectedSize: expectedSize, admitted: admitted
            )
        case .presigned:
            try await uploadPresignedMultipart(
                fileURL: fileURL, grant: grant, expectedSize: expectedSize, admitted: admitted
            )
        }
    }

    private func uploadDynamicMultipart(
        fileURL: URL, grant: CallRecordingUpload, expectedSize: UInt64,
        admitted: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard let initiationURL = grant.initiationURL,
              Self.validDirectURL(initiationURL),
              grant.partURLs == nil, grant.completionURL == nil,
              grant.abortURL == nil
        else { throw BasstokTransportError.invalidResponse }
        var begin = URLRequest(url: initiationURL)
        begin.httpMethod = "PUT"
        begin.timeoutInterval = 60
        begin.setValue("true", forHTTPHeaderField: "opc-multipart")
        try requireCurrentAuthorizationContext()
        try await admitted()
        let (beginData, beginResponse) = try await session.data(for: begin)
        try await admitted()
        guard let beginHTTP = beginResponse as? HTTPURLResponse,
              (200 ..< 300).contains(beginHTTP.statusCode),
              let multipartAdmission = try? decoder.decode(
                  DirectMultipartAdmission.self, from: beginData
              ),
              let multipartURL = Self.directMultipartURL(
                  admission: multipartAdmission.accessURI, relativeTo: initiationURL
              )
        else { throw BasstokTransportError.invalidResponse }

        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let partSize = UInt64(grant.partSize)
            let partCount = (expectedSize + partSize - 1) / partSize
            guard partCount > 0, partCount <= 4_096 else {
                throw BasstokTransportError.payloadTooLarge
            }
            for part in 1 ... partCount {
                try Task.checkCancellation()
                let expected = Int(min(partSize, expectedSize - (part - 1) * partSize))
                guard let bytes = try handle.read(upToCount: expected),
                      bytes.count == expected
                else { throw BasstokTransportError.invalidResponse }
                var request = URLRequest(
                    url: multipartURL.appendingPathComponent(String(part))
                )
                request.httpMethod = "PUT"
                request.httpBody = bytes
                request.timeoutInterval = 120
                request.setValue(
                    "application/octet-stream", forHTTPHeaderField: "Content-Type"
                )
                try requireCurrentAuthorizationContext()
                try await admitted()
                let (_, response) = try await session.data(for: request)
                try await admitted()
                guard let http = response as? HTTPURLResponse,
                      (200 ..< 300).contains(http.statusCode)
                else { throw BasstokTransportError.invalidResponse }
            }
            guard try handle.read(upToCount: 1)?.isEmpty != false else {
                throw BasstokTransportError.invalidResponse
            }
            var commit = URLRequest(url: multipartURL)
            commit.httpMethod = "POST"
            commit.timeoutInterval = 120
            try requireCurrentAuthorizationContext()
            try await admitted()
            let (_, response) = try await session.data(for: commit)
            try await admitted()
            guard let http = response as? HTTPURLResponse,
                  (200 ..< 300).contains(http.statusCode)
            else { throw BasstokTransportError.invalidResponse }
        } catch {
            var abort = URLRequest(url: multipartURL)
            abort.httpMethod = "DELETE"
            abort.timeoutInterval = 30
            if (try? requireCurrentAuthorizationContext()) != nil, (try? await admitted()) != nil {
                _ = try? await session.data(for: abort)
            }
            throw error
        }
    }

    private func uploadPresignedMultipart(
        fileURL: URL, grant: CallRecordingUpload, expectedSize: UInt64,
        admitted: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard grant.partSize > 0 else {
            throw BasstokTransportError.invalidResponse
        }
        let partSize = UInt64(grant.partSize)
        let partCount = (expectedSize + partSize - 1) / partSize
        guard grant.initiationURL == nil,
              let partURLs = grant.partURLs,
              partURLs.count == Int(partCount),
              partCount > 0, partCount <= 4_096,
              let completionURL = grant.completionURL,
              let abortURL = grant.abortURL,
              partURLs.allSatisfy(Self.validDirectURL),
              Self.validDirectURL(completionURL),
              Self.validDirectURL(abortURL)
        else { throw BasstokTransportError.invalidResponse }

        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var etags: [String] = []
            etags.reserveCapacity(partURLs.count)
            for (index, url) in partURLs.enumerated() {
                try Task.checkCancellation()
                let expected = Int(min(
                    partSize, expectedSize - UInt64(index) * partSize
                ))
                guard let bytes = try handle.read(upToCount: expected),
                      bytes.count == expected
                else { throw BasstokTransportError.invalidResponse }
                var request = URLRequest(url: url)
                request.httpMethod = "PUT"
                request.httpBody = bytes
                request.timeoutInterval = 120
                request.setValue(
                    "application/octet-stream", forHTTPHeaderField: "Content-Type"
                )
                try requireCurrentAuthorizationContext()
                try await admitted()
                let (_, response) = try await session.data(for: request)
                try await admitted()
                guard let http = response as? HTTPURLResponse,
                      (200 ..< 300).contains(http.statusCode),
                      let etag = http.value(forHTTPHeaderField: "ETag"),
                      Self.validMultipartETag(etag)
                else { throw BasstokTransportError.invalidResponse }
                etags.append(etag)
            }
            guard try handle.read(upToCount: 1)?.isEmpty != false else {
                throw BasstokTransportError.invalidResponse
            }
            let body = Self.s3CompletionBody(etags)
            var complete = URLRequest(url: completionURL)
            complete.httpMethod = "POST"
            complete.httpBody = Data(body.utf8)
            complete.timeoutInterval = 120
            complete.setValue("application/xml", forHTTPHeaderField: "Content-Type")
            try requireCurrentAuthorizationContext()
            try await admitted()
            let (data, response) = try await session.data(for: complete)
            try await admitted()
            guard let http = response as? HTTPURLResponse,
                  (200 ..< 300).contains(http.statusCode),
                  !String(decoding: data, as: UTF8.self).contains("<Error>")
            else { throw BasstokTransportError.invalidResponse }
        } catch {
            var abort = URLRequest(url: abortURL)
            abort.httpMethod = "DELETE"
            abort.timeoutInterval = 30
            if (try? requireCurrentAuthorizationContext()) != nil, (try? await admitted()) != nil {
                _ = try? await session.data(for: abort)
            }
            throw error
        }
    }

    private static func validMultipartETag(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 1_024 &&
            !value.contains("\r") && !value.contains("\n")
    }

    private static func validDirectURL(_ value: URL) -> Bool {
        value.scheme == "https" && value.host?.isEmpty == false
    }

    private static func s3CompletionBody(_ etags: [String]) -> String {
        let parts = etags.enumerated().map { index, etag in
            let escaped = etag
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
            return "<Part><PartNumber>\(index + 1)</PartNumber>" +
                "<ETag>\(escaped)</ETag></Part>"
        }.joined()
        return "<CompleteMultipartUpload>\(parts)</CompleteMultipartUpload>"
    }

    private static func directMultipartURL(
        admission: String, relativeTo objectURL: URL
    ) -> URL? {
        guard objectURL.scheme == "https", admission.hasPrefix("/p/"),
              var components = URLComponents(
            url: objectURL, resolvingAgainstBaseURL: false
        ) else { return nil }
        components.path = admission
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private func makeRequest(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        authenticated: Bool = true,
        headers: [String: String] = [:],
        timeout: TimeInterval = 30,
        accept: String = "application/json",
        baseURL candidateBaseURL: URL? = nil
    ) throws -> URLRequest {
        let linkedWebsitesPath = "api/v1/member-access/linked-websites"
        if !LinkedWebsiteAvailability.enabled && (path == linkedWebsitesPath || path.hasPrefix(linkedWebsitesPath + "/")) {
            throw CancellationError()
        }
        if method != "GET" && method != "HEAD" && candidateBaseURL == nil {
            try requireCurrentAuthorizationContext()
        }
        guard let baseURL = candidateBaseURL ?? baseURL else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        if publicReadOnly {
            guard (method == "GET" || method == "HEAD"), baseURL == OfficialPostsSource.origin,
                  !headers.keys.contains(where: { ["authorization", "cookie"].contains($0.lowercased()) })
            else { throw BasstokTransportError.invalidResponse }
        }
        let url = try Self.endpointURL(baseURL: baseURL, path: path, query: query)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if publicReadOnly { request.httpShouldHandleCookies = false }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if path.hasPrefix("api/v1/") {
            request.setValue("apple", forHTTPHeaderField: "X-Basstok-Platform")
        }
        request.setValue(AppLocalization.languageCode, forHTTPHeaderField: "Accept-Language")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if authenticated, !publicReadOnly, let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func requireCurrentAuthorizationContext() throws {
        guard let authorizationContext else { return }
        guard APIAuthorizationTaskContext.id == authorizationContext.id else {
            throw APIAuthorizationContextError.staleOrMissingContext
        }
    }

    /// Actor messages from separate MainActor tasks are not an ordering
    /// primitive. A later AppState transition therefore carries a monotonic
    /// generation, and a delayed older configure/update can only fail closed.
    private func admits(_ candidate: APIAuthorizationContext?) -> Bool {
        switch (authorizationContext, candidate) {
        case (nil, nil), (nil, .some(_)):
            return true
        case (.some(_), nil):
            return false
        case let (.some(current), .some(candidate)):
            return candidate.generation > current.generation || candidate == current
        }
    }

    static func endpointURL(
        baseURL: URL,
        path: String,
        query: [URLQueryItem] = []
    ) throws -> URL {
        guard !path.isEmpty, !path.hasPrefix("/"),
              !path.contains("?"), !path.contains("#"),
              var components = URLComponents(
                  url: baseURL, resolvingAgainstBaseURL: false
              ),
              components.percentEncodedPath.isEmpty
        else { throw BasstokTransportError.invalidCommunityAddress }
        components.percentEncodedPath = "/\(path)"
        components.percentEncodedQueryItems = query.isEmpty ? nil : query.map {
            URLQueryItem(
                name: pathSegment($0.name),
                value: $0.value.map(pathSegment)
            )
        }
        guard let url = components.url else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        return url
    }

    private func pageQuery(offset: UInt64, limit: Int) -> [URLQueryItem] {
        [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
    }

    private func urlPathComponent(_ value: String) -> String {
        Self.pathSegment(value)
    }

    static func pathSegment(_ value: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var encoded: [UInt8] = []
        encoded.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if byte >= 0x61 && byte <= 0x7a || byte >= 0x41 && byte <= 0x5a ||
                byte >= 0x30 && byte <= 0x39 || byte == 0x2d || byte == 0x2e ||
                byte == 0x5f || byte == 0x7e
            {
                encoded.append(byte)
            } else {
                encoded.append(0x25)
                encoded.append(hex[Int(byte >> 4)])
                encoded.append(hex[Int(byte & 0x0f)])
            }
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    static func normalizeCommunityAddress(
        _ input: String,
        allowLocalHTTP: Bool
    ) throws -> URL {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.last == "/" { trimmed.removeLast() }
        if trimmed.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", options: .regularExpression) != nil,
           !(allowLocalHTTP && Self.isLocalDevelopmentHost(trimmed)) {
            trimmed += ".basstok.com"
        }
        let hasScheme = trimmed.range(
            of: "^[A-Za-z][A-Za-z0-9+.-]*://",
            options: .regularExpression
        ) != nil
        let bareHost = URLComponents(string: "basstok://\(trimmed)")?.host
        let useLocalHTTP = allowLocalHTTP && bareHost.map(Self.isLocalDevelopmentHost) == true
        let candidate = hasScheme ? trimmed :
            "\(useLocalHTTP ? "http" : "https")://\(trimmed)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.percentEncodedPath.isEmpty,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil,
              components.port.map({ (1 ... 65_535).contains($0) }) ?? true,
              scheme == "https" ||
                (allowLocalHTTP && scheme == "http" && Self.isLocalDevelopmentHost(host))
        else { throw BasstokTransportError.invalidCommunityAddress }
        components.scheme = scheme
        components.host = host
        if scheme == "https" && components.port == 443 ||
            scheme == "http" && components.port == 80
        {
            components.port = nil
        }
        components.path = ""
        guard let url = components.url else { throw BasstokTransportError.invalidCommunityAddress }
        return url
    }

    private static func isLocalDevelopmentHost(_ host: String) -> Bool {
        host.caseInsensitiveCompare("localhost") == .orderedSame ||
            host == "127.0.0.1"
    }

    private static var allowsLocalHTTP: Bool {
        false
    }
}

private struct ReplyMutation: Encodable {
    let body: String
    let parentID: String?
    let assetIDs: [String]

    enum CodingKeys: String, CodingKey {
        case body
        case parentID = "parent_id"
        case assetIDs = "asset_ids"
    }
}

private struct StoryMutation: Encodable {
    let title: String
    let body: String
    let labelIDs: [String]
    let assetIDs: [String]
    let audience: SystemLabel?

    enum CodingKeys: String, CodingKey {
        case title
        case body
        case labelIDs = "labels"
        case assetIDs = "asset_ids"
        case audience
    }
}

private struct SystemLabelSelection: Encodable {
    let label: SystemLabel?

    enum CodingKeys: String, CodingKey { case label }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if let label { try values.encode(label, forKey: .label) }
        else { try values.encodeNil(forKey: .label) }
    }
}

private struct RepliesMutation: Encodable { let paused: Bool }
private struct FeaturedMutation: Encodable { let featured: Bool }
private struct SupporterMutation: Encodable { let supporter: Bool }

struct MessageMutation: Codable, Equatable, Sendable {
    let body: String
    let assetIDs: [String]
    let replyTo: MessageReplyTarget?
    let location: MessageLocation?
    var forwardFrom: MessageForwardSource? = nil

    enum CodingKeys: String, CodingKey {
        case body, location
        case assetIDs = "asset_ids"
        case replyTo = "reply_to"
        case forwardFrom = "forward_from"
    }

    init(body: String, assetIDs: [String] = [], location: MessageLocation? = nil, replyTo: MessageReplyTarget? = nil, forwardFrom: MessageForwardSource? = nil) {
        self.body = body
        self.assetIDs = assetIDs
        self.location = location
        self.replyTo = replyTo
        self.forwardFrom = forwardFrom
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        body = try values.decodeIfPresent(String.self, forKey: .body) ?? ""
        assetIDs = try values.decodeIfPresent([String].self, forKey: .assetIDs) ?? []
        replyTo = try values.decodeIfPresent(MessageReplyTarget.self, forKey: .replyTo)
        location = try values.decodeIfPresent(MessageLocation.self, forKey: .location)
        forwardFrom = try values.decodeIfPresent(MessageForwardSource.self, forKey: .forwardFrom)
        guard forwardFrom.map({ $0.isValid && body.isEmpty && assetIDs.isEmpty && location == nil && replyTo == nil }) ?? true,
              body.utf8.count <= 65536, assetIDs.count <= 256,
              Set(assetIDs).count == assetIDs.count, location?.isValid ?? true, replyTo?.isValid ?? true else {
            throw BasstokTransportError.invalidResponse
        }
    }
}

private struct ChatMutation: Encodable {
    let participantIDs: [String]
    let title: String?

    enum CodingKeys: String, CodingKey {
        case participantIDs = "participant_ids"
        case title
    }
}

private struct PushRegistrationMutation: Encodable {
    let platform: String
    let token: String
    let purpose: String
    let updatesBadge: Bool
    private enum CodingKeys: String, CodingKey { case platform, token, purpose; case updatesBadge = "updates_badge" }
}

private struct TermsAcceptanceMutation: Encodable { let version: String }

private struct MemberAvatarMutation: Encodable {
    let avatar: CanonicalReference?
    private enum CodingKeys: String, CodingKey { case avatar }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if let avatar { try values.encode(avatar, forKey: .avatar) }
        else { try values.encodeNil(forKey: .avatar) }
    }
}

private struct AssetUploadMutation: Encodable {
    let name: String
    let mediaType: String
    let size: UInt64
    let sha256: String
    let contentID: String?
    let chatID: String?
    var mailboxID: String? = nil
    let attachToParent: Bool

    enum CodingKeys: String, CodingKey {
        case name, size, sha256
        case mediaType = "media_type"
        case contentID = "content_id"
        case chatID = "chat_id"
        case mailboxID = "mailbox_id"
        case attachToParent = "attach_to_parent"
    }
}

struct CallSignalMutation: Encodable, Equatable, Sendable {
    let id: String
    let kind: CallSignalKind
    let to: MemberIdentity
    let fromEndpointID: String
    let toEndpointID: String
    let sessionDescription: String?
    let candidate: String?
    let sdpMid: String?
    let sdpMLineIndex: UInt32?

    enum CodingKeys: String, CodingKey {
        case id, kind, candidate
        case to
        case fromEndpointID = "from_endpoint_id", toEndpointID = "to_endpoint_id"
        case sessionDescription = "session_description"
        case sdpMid = "sdp_mid"
        case sdpMLineIndex = "sdp_m_line_index"
    }
}

private struct StartCallMutation: Encodable {
    let id: String
    let participants: [MemberIdentity]
    let media: CallMedia
    let outboundKbps: UInt32

    enum CodingKeys: String, CodingKey {
        case id, participants, media
        case outboundKbps = "outbound_kbps"
    }
}

private struct JoinCallMutation: Encodable {
    let outboundKbps: UInt32
    let expectedEndpointID: String?

    enum CodingKeys: String, CodingKey {
        case outboundKbps = "outbound_kbps"
        case expectedEndpointID = "expected_endpoint_id"
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(outboundKbps, forKey: .outboundKbps)
        // Explicit null means never joined. An omitted field is not authority.
        try values.encode(expectedEndpointID, forKey: .expectedEndpointID)
    }
}

private struct CallRecordingConsentMutation: Encodable {
    let accepted: Bool
    let endpointID: String
    enum CodingKeys: String, CodingKey { case accepted; case endpointID = "endpoint_id" }
}

private struct DirectMultipartAdmission: Decodable {
    let accessURI: String

    enum CodingKeys: String, CodingKey {
        case accessURI = "accessUri"
    }
}

private struct SafetyReportMutation: Encodable {
    let id: String
    let subjectKind: SafetySubjectKind
    let subjectID: String
    let parentID: String?
    let reason: SafetyReportReason
    let details: String?
    let chatOwnerAccountID: String?

    enum CodingKeys: String, CodingKey {
        case id, reason, details
        case subjectKind = "subject_kind"
        case subjectID = "subject_id"
        case parentID = "parent_id"
        case chatOwnerAccountID = "chat_owner_account_id"
    }
}
