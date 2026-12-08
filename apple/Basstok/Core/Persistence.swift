import Foundation
import Security
import CryptoKit

enum PushRegistrationIdentity {
    @MainActor static func installation() -> UUID {
        let defaults = UserDefaults.standard
        let key = "BasstokPushInstallationID"
        let installation = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(installation.uuidString, forKey: key)
        return installation
    }

    static func id(installation: UUID, connection: AccountConnection, memberID: String, sessionToken: String,
                   purpose: String = "activity") -> String {
        let input = [installation.uuidString, connection.baseURL.absoluteString, connection.accountID, memberID, purpose].joined(separator: "\n")
        let digest = HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: SymmetricKey(data: Data(sessionToken.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(hex.dropFirst(range.lowerBound).prefix(range.count))
        }
        return parts.joined(separator: "-")
    }
}

// Each purpose keeps its own saved binding.
enum PushPurpose: String, Codable, Sendable { case activity, phone_call, native_call }

struct PushAccount: Codable, Equatable, Sendable {
    let origin: URL
    let accountID: String
    let memberID: String
    let registrationID: String
    let installation: UUID
    var purpose: PushPurpose = .activity

    var connection: AccountConnection {
        .init(baseURL: origin, accountID: accountID, account: nil)
    }

    var valid: Bool {
        origin.absoluteString.utf8.count <= 2048 && accountID.utf8.count <= 128 && memberID.utf8.count <= 128 &&
            ActivityPush.validReference(accountID) && ActivityPush.validReference(memberID) &&
            UUID(uuidString: registrationID)?.uuidString.lowercased() == registrationID &&
            (try? BasstokAPI.canonicalConnection(connection).baseURL) == origin
    }

    func matches(token: String) -> Bool {
        valid && registrationID == PushRegistrationIdentity.id(installation: installation,
            connection: connection, memberID: memberID, sessionToken: token, purpose: purpose.rawValue)
    }
}

@MainActor
struct PushAccountStore {
    private let defaults: UserDefaults
    let purpose: PushPurpose
    var key: String { "basstok.push-accounts." + purpose.rawValue }

    init(defaults: UserDefaults = .standard, purpose: PushPurpose = .activity) {
        self.defaults = defaults
        self.purpose = purpose
    }

    var accounts: [PushAccount] {
        guard let bytes = defaults.data(forKey: key), bytes.count <= 65536,
              let accounts = try? JSONDecoder().decode([PushAccount].self, from: bytes),
              accounts.count <= 12, accounts.allSatisfy({ $0.valid && $0.purpose == purpose }),
              Set(accounts.map(\.origin)).count == accounts.count,
              Set(accounts.map(\.registrationID)).count == accounts.count else { return [] }
        return accounts
    }

    func remember(_ account: PushAccount) throws {
        let retained = accounts.filter { $0.origin != account.origin }
        guard account.valid, account.purpose == purpose, retained.count < 12,
              !retained.contains(where: { $0.registrationID == account.registrationID }) else {
            throw BasstokTransportError.invalidResponse
        }
        try save([account] + retained)
    }

    func remove(_ account: PushAccount) throws {
        try save(accounts.filter { $0 != account })
    }

    private func save(_ accounts: [PushAccount]) throws {
        let data = try JSONEncoder().encode(accounts)
        guard data.count <= 65536 else { throw BasstokTransportError.invalidResponse }
        defaults.set(data, forKey: key)
    }
}

enum StableIdentity {
    static func uuid() -> String {
        UUID().uuidString.lowercased()
    }

    static func sessionToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw BasstokTransportError.invalidResponse
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

enum AccountDestination: String, Codable, Sendable {
    case account, community
}

struct AccountLink: Codable, Equatable, Identifiable, Sendable {
    let origin: String
    let accountID: String
    let name: String
    let destination: AccountDestination
    var isAdmin: Bool? = nil
    var pendingAdmin: Bool? = nil
    var id: String { origin }
}

enum RecentBasstoks {
    // Hints, never authority.
    static let key = "basstok.recent-origins"
    static let linksKey = "basstok.account-links"
    static let creationDestinationKey = "basstok.creation-destination"
    static func adding(_ origin: String, to previous: [String]) -> [String] {
        Array(([origin] + previous.filter { $0 != origin }).prefix(12))
    }

    static func remembering(_ connection: AccountConnection, destination: AccountDestination?,
                            isAdmin: Bool? = nil, pendingAdmin: Bool? = nil,
                            in previous: [AccountLink]) -> [AccountLink] {
        guard connection.baseURL.host != "basstok.com" else { return previous }
        let origin = connection.baseURL.absoluteString
        let existing = previous.first { $0.origin == origin && $0.accountID == connection.accountID }
        guard let destination = destination ?? existing?.destination else {
            return previous.filter { $0.origin != origin }
        }
        let link = AccountLink(origin: origin, accountID: connection.accountID,
            name: connection.account?.name ?? existing?.name ?? connection.baseURL.host ?? origin, destination: destination,
            isAdmin: isAdmin ?? existing?.isAdmin, pendingAdmin: pendingAdmin ?? existing?.pendingAdmin)
        return Array(([link] + previous.filter { $0.origin != origin }).prefix(128))
    }

    static func links(from data: Data?) -> [AccountLink] {
        guard let data, data.count <= 256 * 1024,
              let links = try? JSONDecoder().decode([AccountLink].self, from: data),
              links.count <= 128, Set(links.map(\.origin)).count == links.count,
              links.allSatisfy({ $0.origin.utf8.count <= 2048 && $0.name.utf8.count <= 1024 &&
                  !$0.accountID.isEmpty && $0.accountID.utf8.count <= 256 }) else { return [] }
        return links
    }

    static func reconciling(_ saved: [SavedCommunity], for source: AccountConnection,
                            in previous: [AccountLink]) throws -> [AccountLink] {
        guard saved.count <= 64, Set(saved.map(\.accountID)).count == saved.count,
              Set(saved.map(\.origin)).count == saved.count else { throw BasstokTransportError.invalidResponse }
        var links = previous.filter { $0.destination == .account }
        for item in saved.reversed() {
            guard let url = URL(string: item.origin) else { throw BasstokTransportError.invalidResponse }
            let origin = try BasstokAPI.canonicalConnection(AccountConnection(baseURL: url,
                accountID: item.accountID, account: nil)).baseURL
            guard origin.absoluteString == item.origin, item.accountID != source.accountID,
                  !item.accountID.isEmpty, item.accountID.utf8.count <= 128,
                  !item.name.isEmpty, item.name.utf8.count <= 1024 else { throw BasstokTransportError.invalidResponse }
            let cached = previous.first { $0.accountID == item.accountID && $0.origin == item.origin }
            links.removeAll { $0.origin == item.origin || $0.accountID == item.accountID }
            links.insert(AccountLink(origin: item.origin, accountID: item.accountID, name: item.name,
                destination: .community, isAdmin: cached?.isAdmin, pendingAdmin: cached?.pendingAdmin), at: 0)
        }
        return Array(links.prefix(128))
    }
}

// The Vault stays in the app's original private group, even when the app also
// belongs to the selected-context Share group. Services are not group isolation.

struct AppPrivateKeychainScope: Sendable {
    let accessGroup: String
    private static let appID = "com.basstok.app"

    init(infoValue: String?, simulator: Bool) throws {
        guard let value = infoValue else { throw BasstokTransportError.invalidResponse }
        if value == Self.appID {
            // An unsigned Simulator build can expand AppIdentifierPrefix to
            // empty. This still names ONE explicit group; Security authorizes it.
            guard simulator else { throw BasstokTransportError.invalidResponse }
        } else {
            let suffix = "." + Self.appID
            guard value.hasSuffix(suffix) else { throw BasstokTransportError.invalidResponse }
            let prefix = value.dropLast(suffix.count).utf8
            guard prefix.count == 10, prefix.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
                throw BasstokTransportError.invalidResponse
            }
        }
        accessGroup = value
    }

    static var current: Self {
        get throws {
            #if targetEnvironment(simulator)
            let simulator = true
            #else
            let simulator = false
            #endif
            return try Self(infoValue: Bundle.main.object(forInfoDictionaryKey: "BasstokPrivateKeychainAccessGroup") as? String,
                            simulator: simulator)
        }
    }

    func query(service: String, account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccessGroup as String: accessGroup]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }
}

// This proof can read one receipt after
// authorization closes. It carries no session or profile information.
struct AccountDeletionHandle: Codable, Equatable, Sendable {
    let accountID: String
    let proof: String

    enum CodingKeys: String, CodingKey {
        case accountID = "account_id"
        case proof
    }

    var valid: Bool {
        !accountID.isEmpty && accountID.utf8.count <= 128 && accountID.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
        } && proof.utf8.count == 64 && proof.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    var digest: String {
        SHA256.hash(data: Data(proof.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

actor SessionVault {
    private struct CandidateInstallation {
        let context: APIAuthorizationContext
        let token: String
    }

    private let service: String
    private let retryQuarantineService = "com.basstok.apple.retry-quarantine"
    private let candidateInstallationSuspension: (@Sendable () async -> Void)?
    private let candidateRemovalSuspension: (@Sendable () async -> Void)?
    private var invalidatedCandidateGeneration: UInt64?
    private var candidateInstallations: [String: CandidateInstallation] = [:]

    init(
        service: String = "com.basstok.apple.session",
        candidateInstallationSuspension: (@Sendable () async -> Void)? = nil,
        candidateRemovalSuspension: (@Sendable () async -> Void)? = nil
    ) {
        self.service = service
        self.candidateInstallationSuspension = candidateInstallationSuspension
        self.candidateRemovalSuspension = candidateRemovalSuspension
    }

    func token(for connection: AccountConnection) throws -> String? {
        if try isRetryQuarantined(for: connection) { return nil }
        return try storedValue(account: account(for: connection))
    }

    private let deletionHandlesAccount = "account-deletion-handles"
    private let maximumDeletionHandles = 128

    func accountDeletionHandles() throws -> [AccountDeletionHandle] {
        guard let raw = try storedValue(account: deletionHandlesAccount) else { return [] }
        guard raw.utf8.count <= 32 * 1024 else { throw BasstokTransportError.invalidResponse }
        let handles = try JSONDecoder().decode([AccountDeletionHandle].self, from: Data(raw.utf8))
        guard handles.count <= maximumDeletionHandles, handles.allSatisfy(\.valid),
              Set(handles.map(\.accountID)).count == handles.count else {
            throw BasstokTransportError.invalidResponse
        }
        return handles
    }

    func prepareAccountDeletionHandle(accountID: String) throws -> AccountDeletionHandle {
        var handles = try accountDeletionHandles()
        if let existing = handles.firstIndex(where: { $0.accountID == accountID }) {
            let handle = handles.remove(at: existing)
            try saveDeletionHandles([handle] + handles)
            return handle
        }
        guard handles.count < maximumDeletionHandles else { throw BasstokTransportError.invalidResponse }
        let handle = AccountDeletionHandle(accountID: accountID, proof: try StableIdentity.sessionToken())
        guard handle.valid else { throw BasstokTransportError.invalidResponse }
        try saveDeletionHandles([handle] + handles)
        return handle
    }

    func acknowledgeAccountDeletion(_ handle: AccountDeletionHandle) throws {
        let handles = try accountDeletionHandles()
        guard handles.contains(handle) else { return }
        try saveDeletionHandles(handles.filter { $0 != handle })
    }

    private func saveDeletionHandles(_ handles: [AccountDeletionHandle]) throws {
        let data = try JSONEncoder().encode(handles)
        guard data.count <= 32 * 1024 else { throw BasstokTransportError.invalidResponse }
        try saveValue(String(decoding: data, as: UTF8.self), account: deletionHandlesAccount)
    }

    func pendingCreation() throws -> EnrollmentRequest? {
        guard let value = try storedValue(account: "pending-creation") else { return nil }
        guard value.utf8.count <= 1024 else { throw BasstokTransportError.invalidResponse }
        let input = try JSONDecoder().decode(EnrollmentRequest.self, from: Data(value.utf8))
        guard input.privacy != nil, input.invitation_token == nil,
              input.completion_token.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let hostname = input.hostname, hostname.isEmpty ||
                hostname.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.basstok\\.com$", options: .regularExpression) != nil
        else { throw BasstokTransportError.invalidResponse }
        if let proof = input.phone_verification_id {
            guard hostname.isEmpty, proof.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw BasstokTransportError.invalidResponse
            }
        }
        return input
    }

    func deviceContactSource(for connection: AccountConnection, memberID: String) throws -> DeviceContactSource? {
        guard let value = try storedValue(account: "contacts|\(account(for: connection))|\(memberID)") else { return nil }
        guard value.utf8.count <= 256 else { throw BasstokTransportError.invalidResponse }
        let result = try JSONDecoder().decode(DeviceContactSource.self, from: Data(value.utf8))
        guard UUID(uuidString: result.sourceID)?.uuidString.lowercased() == result.sourceID else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func saveDeviceContactSource(_ value: DeviceContactSource, replacing expected: DeviceContactSource?,
                         for connection: AccountConnection, memberID: String) throws {
        guard try deviceContactSource(for: connection, memberID: memberID) == expected else { throw CancellationError() }
        let data = try JSONEncoder().encode(value)
        try saveValue(String(decoding: data, as: UTF8.self), account: "contacts|\(account(for: connection))|\(memberID)")
    }

    // A preference never carries caller
    // authorization and never follows a Member into a different Account.
    func phoneCallerIDPreference(for connection: AccountConnection, memberID: String) throws -> PhoneCallerIDPreference {
        let key = try callerIDPreferenceAccount(for: connection, memberID: memberID)
        guard let value = try storedValue(account: key) else { return .basstok }
        guard PhoneCallerIDPreference.validFingerprint(value) else { throw BasstokTransportError.invalidResponse }
        return .verifiedPersonal(value)
    }

    func savePhoneCallerIDPreference(_ value: PhoneCallerIDPreference, replacing expected: PhoneCallerIDPreference,
                                     for connection: AccountConnection, memberID: String) throws {
        let key = try callerIDPreferenceAccount(for: connection, memberID: memberID)
        guard try phoneCallerIDPreference(for: connection, memberID: memberID) == expected else { throw CancellationError() }
        guard value != expected else { return }
        if let fingerprint = value.storedFingerprint {
            guard PhoneCallerIDPreference.validFingerprint(fingerprint) else { throw BasstokTransportError.invalidResponse }
            try saveValue(fingerprint, account: key)
        } else if let fingerprint = expected.storedFingerprint {
            guard try removeToken(ifMatching: fingerprint, account: key) else { throw CancellationError() }
        }
    }

    private func callerIDPreferenceAccount(for connection: AccountConnection, memberID: String) throws -> String {
        guard ActivityPush.validReference(connection.accountID), ActivityPush.validReference(memberID) else {
            throw BasstokTransportError.invalidResponse
        }
        return "caller-id|\(account(for: connection))|\(memberID)"
    }

    func savePendingCreation(_ input: EnrollmentRequest) throws {
        guard input.privacy != nil, input.invitation_token == nil else { throw BasstokTransportError.invalidResponse }
        let data = try JSONEncoder().encode(input)
        guard data.count <= 1024 else { throw BasstokTransportError.invalidResponse }
        try saveValue(String(decoding: data, as: UTF8.self), account: "pending-creation")
    }

    func clearPendingCreation(_ input: EnrollmentRequest) throws {
        guard try pendingCreation() == input,
              let value = try storedValue(account: "pending-creation") else { return }
        _ = try removeToken(ifMatching: value, account: "pending-creation")
    }

    private func storedValue(account: String) throws -> String? {
        var query = try AppPrivateKeychainScope.current.query(service: service, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8)
        else { throw BasstokTransportError.invalidResponse }
        return token == "invalidated" ? nil : token
    }

    func save(_ token: String, for connection: AccountConnection) throws {
        guard try !isRetryQuarantined(for: connection) else {
            throw BasstokTransportError.invalidResponse
        }
        try saveValue(token, account: account(for: connection))
    }

    func saveBackgroundSession(
        _ token: String, for destination: AccountConnection, replacing expected: String?,
        from source: AccountConnection, identifiedBy sourceToken: String, context: APIAuthorizationContext
    ) throws -> Bool {
        guard destination.baseURL != source.baseURL, destination.accountID != source.accountID,
              candidateInstallations[account(for: destination)] == nil,
              invalidatedCandidateGeneration.map({ $0 < context.generation }) ?? true,
              try self.token(for: source) == sourceToken, try self.token(for: destination) == expected else {
            return false
        }
        try save(token, for: destination)
        return true
    }

    func restoreBackgroundSession(_ expected: String?, replacing candidate: String, for destination: AccountConnection) throws {
        let key = account(for: destination)
        guard candidateInstallations[key] == nil, try storedValue(account: key) == candidate else { return }
        if let expected {
            try save(expected, for: destination)
        } else {
            _ = try removeToken(ifMatching: candidate, account: key)
        }
    }

    private func saveValue(_ token: String, account: String) throws {
        let deleteQuery = try AppPrivateKeychainScope.current.query(service: service, account: account)
        let updated = SecItemUpdate(deleteQuery as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw BasstokTransportError.invalidResponse }
        var addQuery = deleteQuery
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
            throw BasstokTransportError.invalidResponse
        }
    }

    /// Install one passkey candidate only while its AppState authorization
    /// fence is still newer than every locally invalidated attempt. Carrying
    /// the fence into this actor makes a delayed older hop harmless even when
    /// it arrives after a newer connect or disconnect.
    @discardableResult
    func installCandidate(
        _ token: String,
        for connection: AccountConnection,
        authorizationContext: APIAuthorizationContext
    ) async throws -> Bool {
        await candidateInstallationSuspension?()
        if let invalidatedCandidateGeneration,
           authorizationContext.generation <= invalidatedCandidateGeneration {
            return false
        }
        let account = account(for: connection)
        if let installed = candidateInstallations[account] {
            guard authorizationContext.generation > installed.context.generation ||
                    (authorizationContext == installed.context &&
                        token == installed.token) else {
                return false
            }
        }
        try save(token, for: connection)
        candidateInstallations[account] = CandidateInstallation(
            context: authorizationContext,
            token: token
        )
        return true
    }

    /// Once the exact candidate has been accepted by the server, its Keychain
    /// value is an ordinary saved session and no longer belongs to speculative
    /// attempt cleanup.
    @discardableResult
    func commitCandidate(
        _ token: String,
        for connection: AccountConnection,
        authorizationContext: APIAuthorizationContext
    ) -> Bool {
        let account = account(for: connection)
        guard let installed = candidateInstallations[account],
              installed.context == authorizationContext,
              installed.token == token else { return false }
        candidateInstallations[account] = nil
        return true
    }

    /// Fence all candidate installs captured under this or an older AppState
    /// authorization generation. The tombstone is recorded before cleanup so
    /// a delayed writer cannot become eligible even if Keychain removal fails.
    func fenceCandidateInstallations(
        through authorizationContext: APIAuthorizationContext
    ) throws {
        invalidatedCandidateGeneration = max(
            invalidatedCandidateGeneration ?? 0,
            authorizationContext.generation
        )
        let superseded = candidateInstallations.filter {
            $0.value.context.generation <= authorizationContext.generation
        }
        for (account, installed) in superseded {
            _ = try removeToken(ifMatching: installed.token, account: account)
            candidateInstallations[account] = nil
        }
    }

    func removeToken(for connection: AccountConnection) throws {
        let query = try AppPrivateKeychainScope.current.query(service: service, account: account(for: connection))
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BasstokTransportError.invalidResponse
        }
    }

    /// Remove only the candidate written by one authentication attempt. The
    /// actor makes the comparison and delete indivisible with respect to every
    /// other Basstok Keychain operation, so a superseded attempt cannot erase
    /// a newer same-origin candidate.
    @discardableResult
    func removeToken(
        ifMatching expectedToken: String,
        for connection: AccountConnection
    ) async throws -> Bool {
        await candidateRemovalSuspension?()
        return try removeToken(
            ifMatching: expectedToken,
            account: account(for: connection)
        )
    }

    /// Remove only the candidate still owned by the exact authentication
    /// attempt. A committed or replacement credential is never affected.
    @discardableResult
    func removeCandidate(
        _ expectedToken: String,
        for connection: AccountConnection,
        authorizationContext: APIAuthorizationContext
    ) async throws -> Bool {
        await candidateRemovalSuspension?()
        let account = account(for: connection)
        guard let installed = candidateInstallations[account],
              installed.context == authorizationContext,
              installed.token == expectedToken else { return false }
        let removed = try removeToken(
            ifMatching: expectedToken,
            account: account
        )
        candidateInstallations[account] = nil
        return removed
    }

    private func removeToken(
        ifMatching expectedToken: String,
        account: String
    ) throws -> Bool {
        var query = try AppPrivateKeychainScope.current.query(service: service, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let readStatus = SecItemCopyMatching(query as CFDictionary, &item)
        if readStatus == errSecItemNotFound { return false }
        guard readStatus == errSecSuccess,
              let data = item as? Data,
              String(data: data, encoding: .utf8) == expectedToken else {
            if readStatus == errSecSuccess { return false }
            throw BasstokTransportError.invalidResponse
        }
        var deleteQuery = query
        deleteQuery[kSecMatchLimit as String] = nil
        deleteQuery[kSecReturnData as String] = nil
        guard SecItemDelete(deleteQuery as CFDictionary) == errSecSuccess else {
            throw BasstokTransportError.invalidResponse
        }
        return true
    }

    /// Authorization closure needs a proven durable credential invalidation.
    /// A Keychain delete can fail independently of an update, so overwrite the
    /// existing bearer with a deliberately invalid value as the terminal
    /// fallback instead of leaving the old credential eligible after relaunch.
    func invalidateToken(for connection: AccountConnection) throws {
        let account = account(for: connection)
        let query = try AppPrivateKeychainScope.current.query(service: service, account: account)
        let deleted = SecItemDelete(query as CFDictionary)
        if deleted == errSecSuccess || deleted == errSecItemNotFound { return }
        let invalidated = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: Data("invalidated".utf8)] as CFDictionary
        )
        guard invalidated == errSecSuccess else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func isRetryQuarantined(for connection: AccountConnection) throws -> Bool {
        var query = try AppPrivateKeychainScope.current.query(service: retryQuarantineService, account: account(for: connection))
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else {
            throw BasstokTransportError.invalidResponse
        }
        return true
    }

    func quarantineRetryState(for connection: AccountConnection) throws {
        let account = account(for: connection)
        let query = try AppPrivateKeychainScope.current.query(service: retryQuarantineService, account: account)
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = Data([1])
        let status = SecItemAdd(item as CFDictionary, nil)
        // Presence is the complete fail-closed meaning of this marker. Never
        // delete an already-proven marker merely to rewrite the same value: a
        // failed replacement would briefly make stale credentials eligible.
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func clearRetryQuarantine(for connection: AccountConnection) throws {
        let query = try AppPrivateKeychainScope.current.query(service: retryQuarantineService, account: account(for: connection))
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func removeAll() throws {
        let query = try AppPrivateKeychainScope.current.query(service: service)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BasstokTransportError.invalidResponse
        }
    }

    private func account(for connection: AccountConnection) -> String {
        "\(connection.baseURL.absoluteString)|\(connection.accountID)"
    }
}

// Launch revalidates the selected membership before reading any private presentation.
// Decode only these identifiers, including when an older snapshot contains whole feeds.
struct SavedAccountSelection: Codable, Equatable, Sendable {
    private struct Route: Codable, Equatable, Sendable {
        let baseURL: URL
        let accountID: String
    }
    private struct MemberReference: Codable, Equatable, Sendable { let id: String }
    private let route: Route
    private let member: MemberReference?
    private enum CodingKeys: String, CodingKey { case route = "connection", member }

    init(connection: AccountConnection, memberID: String?) {
        route = Route(baseURL: connection.baseURL, accountID: connection.accountID)
        member = memberID.map(MemberReference.init(id:))
    }

    var connection: AccountConnection { .init(baseURL: route.baseURL, accountID: route.accountID, account: nil) }
    var memberID: String? { member?.id }
}

actor SnapshotStore {
    private let fileManager: FileManager
    private let fileURL: URL
    private let saveSuspension: (@Sendable (UInt64) async -> Void)?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var latestGeneration: UInt64 = 0
    private var tombstoneGeneration: UInt64?

    init(
        fileManager: FileManager = .default,
        baseDirectory: URL? = nil,
        saveSuspension: (@Sendable (UInt64) async -> Void)? = nil
    ) {
        self.fileManager = fileManager
        self.saveSuspension = saveSuspension
        let base = baseDirectory ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = base.appendingPathComponent("Basstok", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("snapshot.json")
    }

    func load() -> SavedAccountSelection? {
        guard let data = try? Data(contentsOf: fileURL),
              let selection = try? decoder.decode(SavedAccountSelection.self, from: data) else { return nil }
        // Compact older payloads even if launch is offline. A failed rewrite can retry on next launch.
        if let compact = try? encoder.encode(selection), compact.count < data.count {
            try? compact.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        }
        return selection
    }

    func save(_ snapshot: SavedAccountSelection, generation: UInt64 = 0) async throws {
        await saveSuspension?(generation)
        guard generation >= latestGeneration,
              tombstoneGeneration.map({ generation > $0 }) ?? true else { return }
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        latestGeneration = generation
    }

    /// Authorization closure must never leave an older sensitive snapshot
    /// eligible after relaunch. If replacement fails, remove the snapshot as
    /// the fail-closed representation and report whether replacement won.
    func saveClosureOrDiscard(
        _ snapshot: SavedAccountSelection,
        generation: UInt64
    ) async throws {
        do {
            try await save(snapshot, generation: generation)
        } catch {
            do {
                try fileManager.removeItem(at: fileURL)
            } catch let removal as CocoaError where removal.code == .fileNoSuchFile {
                // Absence is already the desired fail-closed state.
            }
            latestGeneration = max(latestGeneration, generation)
            tombstoneGeneration = max(tombstoneGeneration ?? 0, generation)
        }
    }

    func discardProven(generation: UInt64) throws {
        guard generation >= latestGeneration else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already absent.
        }
        latestGeneration = generation
        tombstoneGeneration = max(tombstoneGeneration ?? 0, generation)
    }
}

struct PendingReplyMutation: Codable, Equatable, Sendable {
    let body: String
    let destination: StoryDestination
    let parentCommentID: String?
    let attachments: [UploadAttachment]
}

struct PendingMessageMutation: Codable, Equatable, Sendable {
    let body: String
    let chatID: ChatLocator
    let attachments: [UploadAttachment]
    var location: MessageLocation? = nil
    var replyTo: MessageReplyTarget? = nil
    var forwardFrom: MessageForwardSource? = nil
}

struct PendingChatCreation: Codable, Equatable, Sendable {
    let participantIDs: [String]
    let title: String?
}


struct PendingCallingText: Codable, Equatable, Sendable {
    let chatID: ChatLocator
    let input: SIPMessageInput
}


struct PendingCallRecording: Codable, Equatable, Sendable {
    let target: CallRecordingTarget
    let declaration: CallRecordingDeclaration
    let fileURL: URL

    var attachment: UploadAttachment {
        UploadAttachment(id: declaration.id, name: declaration.name,
            mediaType: declaration.mediaType, fileURL: fileURL)
    }
}

enum PendingMutationPayload: Codable, Equatable, Sendable {
    case comment(PendingReplyMutation)
    case message(PendingMessageMutation)
    case chatCreation(PendingChatCreation)
    case callingText(PendingCallingText)
    case callRecording(PendingCallRecording)

    var allowsAutomaticRetry: Bool {
        switch self {
        case .comment, .message, .chatCreation: true
        case .callingText, .callRecording: false
        }
    }

    var attachments: [UploadAttachment] {
        switch self {
        case let .comment(comment): comment.attachments
        case let .message(message): message.attachments
        case let .callRecording(recording): [recording.attachment]
        case .chatCreation, .callingText: []
        }
    }
}

struct PendingMutation: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let accountScopeKey: String
    let author: MemberIdentity
    let createdAt: Date
    let payload: PendingMutationPayload

    var attachments: [UploadAttachment] { payload.attachments }
}

actor MutationOutbox {
    private let maximumCount = 64
    private let maximumAttachmentBytes = 32 * 1024 * 1024
    private let fileURL: URL
    private let fileManager: FileManager
    private var entries: [PendingMutation]
    private let encoder = JSONEncoder()

    init(fileManager: FileManager = .default, baseDirectory: URL? = nil) {
        self.fileManager = fileManager
        let base = baseDirectory ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = base.appendingPathComponent("Basstok", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("outbox.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([PendingMutation].self, from: data) {
            entries = Array(decoded.suffix(maximumCount))
        } else {
            entries = []
        }
    }

    func all() -> [PendingMutation] { entries }

    func append(_ mutation: PendingMutation) throws {
        if let existing = entries.first(where: { $0.id == mutation.id }) {
            guard existing == mutation else { throw BasstokTransportError.invalidResponse }
            return
        }
        try appendNew(mutation)
    }

    func appendOrReuseChatCreation(
        _ mutation: PendingMutation
    ) throws -> PendingMutation {
        guard case let .chatCreation(candidate) = mutation.payload else {
            throw BasstokTransportError.invalidResponse
        }
        if let existing = entries.first(where: {
            $0.accountScopeKey == mutation.accountScopeKey &&
                $0.author == mutation.author &&
                $0.payload == .chatCreation(candidate)
        }) {
            return existing
        }
        try append(mutation)
        return mutation
    }

    func appendOrReuseCallingText(_ mutation: PendingMutation) throws -> PendingMutation {
        guard case let .callingText(candidate) = mutation.payload, candidate.input.isValid else {
            throw BasstokTransportError.invalidResponse
        }
        if let existing = entries.first(where: {
            guard case let .callingText(previous) = $0.payload else { return false }
            return $0.accountScopeKey == mutation.accountScopeKey && $0.author == mutation.author &&
                previous.chatID == candidate.chatID
        }) {
            guard existing.payload == mutation.payload else { throw BasstokTransportError.invalidResponse }
            return existing
        }
        try append(mutation)
        return mutation
    }

    func appendOrReuseCallRecording(_ mutation: PendingMutation) throws -> PendingMutation {
        guard case let .callRecording(recording) = mutation.payload,
              recording.declaration.id == mutation.id else { throw BasstokTransportError.invalidResponse }
        if let existing = entries.first(where: { $0.id == mutation.id }) {
            guard existing.accountScopeKey == mutation.accountScopeKey, existing.author == mutation.author,
                  existing.payload == mutation.payload else { throw BasstokTransportError.invalidResponse }
            return existing
        }
        try append(mutation)
        return mutation
    }

    private func appendNew(_ mutation: PendingMutation) throws {
        guard entries.count < maximumCount else {
            throw BasstokAPIError(
                status: 503,
                code: "pending_work_full",
                message: localized("Finish sending saved work before creating more."),
                retryable: true,
                retryAfter: nil
            )
        }
        let retainedBytes = entries.flatMap(\.attachments).reduce(0) {
            $0 + ($1.data?.count ?? 0)
        }
        let requestedBytes = mutation.attachments.reduce(0) {
            $0 + ($1.data?.count ?? 0)
        }
        guard retainedBytes + requestedBytes <= maximumAttachmentBytes else {
            throw BasstokAPIError(
                status: 503,
                code: "pending_attachments_full",
                message: localized("Finish sending saved attachments before adding more."),
                retryable: true,
                retryAfter: nil
            )
        }
        let updated = entries + [mutation]
        try persist(updated)
        entries = updated
    }

    func remove(id: String) throws {
        let updated = entries.filter { $0.id != id }
        try persist(updated)
        entries = updated
    }

    @discardableResult
    func discard(ids: Set<String>) -> Bool {
        guard !ids.isEmpty else { return true }
        let updated = entries.filter { !ids.contains($0.id) }
        do {
            try persist(updated)
            entries = updated
            return true
        } catch {
            // Authorization closure is fail-closed. If retaining unrelated
            // entries cannot be persisted, drop the whole local retry file
            // rather than permit a revoked mutation to return after relaunch.
            entries = []
            do {
                try fileManager.removeItem(at: fileURL)
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return true
            } catch {
                return false
            }
        }
    }

    @discardableResult
    func discardAll() -> Bool {
        let discarded = discard(ids: Set(entries.map(\.id)))
        if entries.isEmpty {
            do {
                try fileManager.removeItem(at: fileURL)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already absent.
            } catch {
                return false
            }
        }
        return discarded
    }

    private func persist(_ updated: [PendingMutation]) throws {
        let data = try encoder.encode(updated)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

struct PendingStoryDraft: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let accountScopeKey: String
    let authorMemberID: String
    let title: String
    let body: String
    let labelIDs: [String]
    let audience: SystemLabel?
    let attachments: [UploadAttachment]
    let createdAt: Date
}

actor StoryDraftOutbox {
    private let maximumAttachmentCount = 8
    private let maximumAttachmentBytes = 32 * 1024 * 1024
    private let fileURL: URL
    private let fileManager: FileManager
    private var draft: PendingStoryDraft?
    private let encoder = JSONEncoder()

    init(fileManager: FileManager = .default, baseDirectory: URL? = nil) {
        self.fileManager = fileManager
        let base = baseDirectory ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = base.appendingPathComponent("Basstok", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("pending-content.json")
        if let data = try? Data(contentsOf: fileURL) {
            draft = try? JSONDecoder().decode(PendingStoryDraft.self, from: data)
        }
    }

    func pending() -> PendingStoryDraft? { draft }

    func save(_ candidate: PendingStoryDraft) throws {
        guard candidate.attachments.count <= maximumAttachmentCount,
              candidate.attachments.reduce(0, { $0 + ($1.data?.count ?? 0) })
                <= maximumAttachmentBytes else {
            throw BasstokTransportError.payloadTooLarge
        }
        if let draft {
            guard draft == candidate else {
                throw BasstokAPIError(
                    status: 503,
                    code: "pending_content_exists",
                    message: localized("Finish publishing the saved Content before creating another."),
                    retryable: true,
                    retryAfter: nil
                )
            }
            return
        }
        try persist(candidate)
        draft = candidate
    }

    func remove(id: String) throws {
        guard draft?.id == id else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Already absent.
        }
        draft = nil
    }

    @discardableResult
    func discardAll() -> Bool {
        do {
            try fileManager.removeItem(at: fileURL)
            draft = nil
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            draft = nil
            return true
        } catch {
            draft = nil
            return false
        }
    }

    private func persist(_ candidate: PendingStoryDraft) throws {
        try encoder.encode(candidate).write(
            to: fileURL,
            options: [.atomic, .completeFileProtectionUnlessOpen]
        )
    }
}
