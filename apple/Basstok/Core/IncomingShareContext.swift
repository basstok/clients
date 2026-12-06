import Foundation
import Security

enum IncomingShareError: Error, Equatable {
    case unavailable, stale, invalidInput, tooLarge, changedFile, unsupported, rejected(Int), unconfirmed
}

struct IncomingShareOwner: Codable, Equatable, Hashable, Sendable {
    let accountID: String
    let memberID: String
    enum CodingKeys: String, CodingKey { case accountID = "account_id", memberID = "member_id" }
    var valid: Bool { Self.validID(accountID) && Self.validID(memberID) }
    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && ![".", "..", "index"].contains(value) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }
}


struct IncomingShareContext: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let version: Int
    let generation: UUID
    let origin: URL
    let owner: IncomingShareOwner
    let accountName: String
    let memberName: String
    let token: String
    var description: String { "IncomingShareContext(redacted)" }
    var debugDescription: String { description }

    init(origin: URL, owner: IncomingShareOwner, accountName: String, memberName: String, token: String) throws {
        version = 1; generation = UUID(); self.origin = Self.normalizedOrigin(origin); self.owner = owner
        self.accountName = accountName; self.memberName = memberName; self.token = token
        guard valid else { throw IncomingShareError.invalidInput }
    }

    private var validOrigin: Bool {
        return origin.scheme == "https" && origin.host?.isEmpty == false &&
            origin.user == nil && origin.password == nil && origin.port == nil
    }
    private var valid: Bool {
        version == 1 && owner.valid && validOrigin && origin.query == nil && origin.fragment == nil &&
            ["", "/"].contains(origin.path) && token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            [accountName, memberName].allSatisfy { !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
    }

    static func normalizedOrigin(_ origin: URL) -> URL {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false), components.path == "/" else { return origin }
        components.path = ""
        return components.url ?? origin
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 4096, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["version", "generation", "origin", "owner", "accountName", "memberName", "token"],
              let owner = object["owner"] as? [String: Any], Set(owner.keys) == ["account_id", "member_id"] else {
            throw IncomingShareError.invalidInput
        }
        let context = try JSONDecoder().decode(Self.self, from: data)
        guard context.valid else { throw IncomingShareError.invalidInput }
        return context
    }
}

struct IncomingShareKeychain: Sendable {
    let group: String
    private let service = "com.basstok.incoming-share.selected"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: "current", kSecAttrAccessGroup as String: group,
         kSecAttrSynchronizable as String: false]
    }
    static var configured: Self? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "BasstokIncomingShareAccessGroup") as? String,
              !group.isEmpty, !group.contains("$") else { return nil }
        return Self(group: group)
    }
    func read() throws -> IncomingShareContext? {
        var request = query
        request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw IncomingShareError.unavailable }
        return try IncomingShareContext.decode(data)
    }
#if !BASSTOK_SHARE_EXTENSION
    func replace(_ context: IncomingShareContext) throws {
        let data = try JSONEncoder().encode(context)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw IncomingShareError.unavailable }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw IncomingShareError.unavailable }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status != errSecSuccess && status != errSecItemNotFound else { return }
        let invalidated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data()] as CFDictionary)
        guard invalidated == errSecSuccess else { throw IncomingShareError.unavailable }
    }
#endif
}

#if !BASSTOK_SHARE_EXTENSION
@MainActor
final class IncomingSharePublisher {
    private var published: IncomingShareContext?
    private let writeItem: (IncomingShareContext) throws -> Void
    private let clearItem: () throws -> Void
    init(write: @escaping (IncomingShareContext) throws -> Void, clear: @escaping () throws -> Void) {
        writeItem = write; clearItem = clear
    }
    convenience init() {
#if targetEnvironment(simulator)
        self.init(write: { _ in }, clear: {})
#else
        let keychain = IncomingShareKeychain.configured
        self.init(write: { try keychain?.replace($0) }, clear: { try keychain?.clear() })
#endif
    }
    func clear() {
        published = nil
        do { try clearItem() }
        catch { preconditionFailure("Basstok could not close its selected sharing context") }
    }
    func publish(origin: URL, owner: IncomingShareOwner, accountName: String, memberName: String, token: String) {
        if let published, published.origin == origin, published.owner == owner, published.token == token,
           published.accountName == accountName, published.memberName == memberName { return }
        clear()
        do {
            let value = try IncomingShareContext(origin: origin, owner: owner, accountName: accountName, memberName: memberName, token: token)
            try writeItem(value)
            published = value
        } catch { published = nil }
    }
}
#endif
