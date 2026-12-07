import CryptoKit
import Foundation
import Security
import SQLite3

struct PrivateMessagingOwner: Codable, Equatable, Sendable {
    let origin: URL
    let member: MemberIdentity
    let jid: String

    var valid: Bool {
        origin.scheme == "https" && origin.host != nil && origin.user == nil && origin.password == nil &&
            origin.query == nil && origin.fragment == nil && origin.absoluteString.utf8.count <= 2048 &&
            ActivityPush.validReference(member.accountID) && ActivityPush.validReference(member.memberID) &&
            PrivateMessagingProfile.validJID(jid)
    }

    var storageKey: String {
        Self.digest([origin.absoluteString, member.accountID, member.memberID, jid])
    }

    static func digest(_ values: [String]) -> String {
        SHA256.hash(data: Data(values.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct PrivateMessagingDeviceIdentity: Codable, Equatable, Sendable {
    let recipient: MemberIdentity
    let jid: String
    let device: UInt32
    let identityKey: Data

    var valid: Bool {
        ActivityPush.validReference(recipient.accountID) && ActivityPush.validReference(recipient.memberID) &&
            PrivateMessagingProfile.validJID(jid) && device > 0 && PrivateMessagingBundle.keyShape(identityKey)
    }

    var binding: String {
        PrivateMessagingOwner.digest([recipient.accountID, recipient.memberID, jid,
                                      String(device), identityKey.base64EncodedString()])
    }

    var conversation: String { Self.conversation(recipient, jid: jid) }

    static func conversation(_ recipient: MemberIdentity, jid: String) -> String {
        PrivateMessagingOwner.digest([recipient.accountID, recipient.memberID, jid])
    }
}

struct PrivateMessagingTrust: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case remembered, verified }

    let device: PrivateMessagingDeviceIdentity
    let status: Status

    func recognizing(_ observed: PrivateMessagingDeviceIdentity, independentlyVerified: Bool) throws -> Self {
        guard device == observed, observed.valid else { throw PrivateMessagingStateError.identityChanged }
        return .init(device: device, status: independentlyVerified ? .verified : status)
    }
}

struct PrivateMessagingPendingSend: Codable, Equatable, Sendable {
    let origin: UUID
    let body: String
    let envelope: PrivateMessagingEnvelope

    var valid: Bool {
        (1...PrivateMessagingEnvelope.maximumBodyBytes).contains(body.utf8.count) &&
            envelope.valid && envelope.ciphertext != nil && envelope.keys.count == 1
    }

    var originID: String { origin.uuidString.lowercased() }
}

enum PrivateMessagingStateError: Error, Equatable, Sendable {
    case unavailable, readFailed, writeFailed, identityChanged, existingInstallation
}


// SQLite groups encrypted rows into one owner-local transaction. A page only
// loads its known archive IDs, independent of the number of older messages.
actor PrivateMessagingState {
    struct Heartbeat: Codable, Equatable, Sendable {
        let incoming: String
        let envelope: PrivateMessagingEnvelope

        var origin: String { "omemo-heartbeat-\(incoming)" }
        var valid: Bool {
            PrivateMessagingCredential.validHex(incoming) && envelope.valid &&
                envelope.ciphertext == nil && envelope.keys.count == 1
        }
    }

    struct Peer: Codable, Sendable {
        var trust: PrivateMessagingTrust
        var ratchet: Data
        var pending: PrivateMessagingPendingSend?
        var heartbeat: Heartbeat?
        var catchUp: String? = nil

        func valid(localID: UInt32) -> Bool {
            let remote = trust.device.device
            return trust.device.valid && ratchet.count <= Int(BasstokOmemoMaxState) &&
                (catchUp.map(PrivateMessagingCredential.validHex) ?? true) &&
                (pending.map { $0.valid && $0.envelope.senderDevice == localID && $0.envelope.keys.first?.device == remote } ?? true) &&
                (heartbeat.map { $0.valid && $0.envelope.senderDevice == localID && $0.envelope.keys.first?.device == remote } ?? true)
        }
    }

    struct Device: Codable, Sendable {
        let owner: PrivateMessagingOwner
        let id: UInt32
        var keys: Data
        var login: PrivateMessagingCredential?
        var credentialInventoryBeforeIssue: Set<String>?
        var published: Bool

        var valid: Bool {
            owner.valid && id > 0 && (1...Int(BasstokOmemoMaxState)).contains(keys.count) &&
                (login.map { PrivateMessagingCredential.validHex($0.id) && PrivateMessagingCredential.validHex($0.password) } ?? true) &&
                (credentialInventoryBeforeIssue.map {
                    $0.count <= PrivateMessagingCredential.maximumActive && $0.allSatisfy(PrivateMessagingCredential.validHex)
                } ?? true) &&
                !(login != nil && credentialInventoryBeforeIssue != nil)
        }
    }

    struct Snapshot: Sendable {
        var device: Device?
        var peer: Peer?
        var attribution: String?
    }

    struct History: Codable, Equatable, Sendable {
        let body: String?
        let envelopeDigest: Data

        init(body: String?, envelope: PrivateMessagingEnvelope) throws {
            self.body = body
            envelopeDigest = try Self.digest(envelope)
        }

        var valid: Bool {
            envelopeDigest.count == 32 &&
                (body.map { (1...PrivateMessagingEnvelope.maximumBodyBytes).contains($0.utf8.count) } ?? true)
        }

        func matches(_ envelope: PrivateMessagingEnvelope) throws -> Bool {
            envelopeDigest == (try Self.digest(envelope))
        }

        private static func digest(_ envelope: PrivateMessagingEnvelope) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return Data(SHA256.hash(data: try encoder.encode(envelope)))
        }
    }

    struct ArchivedWrite: Sendable {
        let id: String
        let value: History
    }

    struct Change<Result: Sendable>: Sendable {
        let result: Result
        var archive: ArchivedWrite?
    }

    private struct WrappingKey {
        let value: SymmetricKey
        let initializing: Bool

        var bytes: Data {
            value.withUnsafeBytes { Data([initializing ? 0 : 1]) + Data($0) }
        }
    }

    private let scope: AppPrivateKeychainScope
    private let owner: PrivateMessagingOwner
    private let service = "com.basstok.app.private-messaging.v1"
    private let directory: URL
    private let file: URL
    private let conversation: String?
    private static let maximumStateBytes = 768 * 1024
    private static let maximumArchiveBytes = 512 * 1024
    private static let persistenceLock = NSLock()

    init(owner: PrivateMessagingOwner, recipient: PrivateMessagingRecipient? = nil, scope: AppPrivateKeychainScope,
         support: URL) throws {
        guard owner.valid, support.isFileURL else { throw PrivateMessagingStateError.unavailable }
        if let recipient {
            guard recipient.valid, owner.member != recipient.identity, owner.jid != recipient.jid
            else { throw PrivateMessagingStateError.unavailable }
        }
        self.scope = scope
        self.owner = owner
        conversation = recipient.map { PrivateMessagingDeviceIdentity.conversation($0.identity, jid: $0.jid) }
        directory = support.appending(path: "PrivateMessaging-v1", directoryHint: .isDirectory)
        file = directory.appending(path: owner.storageKey + ".sqlite")
    }

    func snapshot() throws -> Snapshot {
        try Self.persistenceLock.withLock {
            guard let pair = try existing() else { return .init(device: nil, peer: nil, attribution: nil) }
            defer { sqlite3_close(pair.db) }
            return try snapshot(pair.db, key: pair.key)
        }
    }

    func history(id: String) throws -> History? {
        let row = try archiveRow(id)
        return try Self.persistenceLock.withLock {
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            let value: History? = try read(row, db: pair.db, key: pair.key, maximum: Self.maximumArchiveBytes)
            guard value.map(\.valid) ?? true else { throw PrivateMessagingStateError.readFailed }
            return value
        }
    }

    func historicalAttribution(for rows: [PrivateMessagingInboxRow]) throws -> [String: String] {
        guard conversation == nil, rows.count <= 16 else { throw PrivateMessagingStateError.readFailed }
        let missing = rows.filter { $0.peer.displayName == nil }
        guard !missing.isEmpty else { return [:] }
        return try Self.persistenceLock.withLock {
            guard let pair = try existing() else { return [:] }
            defer { sqlite3_close(pair.db) }
            var result: [String: String] = [:]
            for row in missing {
                let conversation = PrivateMessagingDeviceIdentity.conversation(row.peer.identity, jid: row.peer.jid)
                let name: String? = try read("attribution/" + conversation, db: pair.db, key: pair.key, maximum: 2048)
                if let name, Self.validAttribution(name) { result[row.id] = name }
            }
            return result
        }
    }

    /// A successful durable append commits the resulting keys, ratchet,
    /// deduplication row and staged response before returning to the network.
    func update<Result: Sendable>(_ mutation: @Sendable (inout Snapshot) throws -> Change<Result>) throws -> Result {
        try Self.persistenceLock.withLock {
            try Task.checkCancellation()
            if let pair = try existing() {
                defer { sqlite3_close(pair.db) }
                return try transaction(pair.db) {
                    var current = try snapshot(pair.db, key: pair.key)
                    let change = try mutation(&current)
                    try save(current, change: change, db: pair.db, key: pair.key)
                    return change.result
                }
            }
            var current = Snapshot(device: nil, peer: nil, attribution: nil)
            let change = try mutation(&current)
            try validate(current)
            try prepareDirectory()
            let pair = try create()
            defer { sqlite3_close(pair.db) }
            try transaction(pair.db) {
                try execute("CREATE TABLE vault (row TEXT PRIMARY KEY, sealed BLOB NOT NULL) WITHOUT ROWID", db: pair.db)
                try save(current, change: change, db: pair.db, key: pair.key)
            }
            try finishInitialization(pair.key)
            return change.result
        }
    }

    private func transaction<Result>(_ db: OpaquePointer, _ mutation: () throws -> Result) throws -> Result {
        try execute("BEGIN IMMEDIATE", db: db)
        var committed = false
        defer { if !committed { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        let result = try mutation()
        try Task.checkCancellation()
        try execute("COMMIT", db: db)
        committed = true
        return result
    }

    private func validate(_ snapshot: Snapshot) throws {
        guard let device = snapshot.device, device.owner == owner, device.valid,
              snapshot.peer.map({ $0.valid(localID: device.id) && $0.trust.device.conversation == conversation }) ?? true,
              snapshot.attribution.map(Self.validAttribution) ?? true
        else { throw PrivateMessagingStateError.writeFailed }
    }

    private var peerRow: String? { conversation.map { "peer/" + $0 } }
    private var attributionRow: String? { conversation.map { "attribution/" + $0 } }

    private func save<Result>(_ snapshot: Snapshot, change: Change<Result>, db: OpaquePointer, key: SymmetricKey) throws {
        try validate(snapshot)
        guard let device = snapshot.device else { throw PrivateMessagingStateError.writeFailed }
        try write(device, to: "device", db: db, key: key, maximum: Self.maximumStateBytes)
        if let peer = snapshot.peer {
            guard let peerRow else { throw PrivateMessagingStateError.writeFailed }
            try write(peer, to: peerRow, db: db, key: key, maximum: Self.maximumStateBytes)
        }
        if let attribution = snapshot.attribution {
            guard let attributionRow else { throw PrivateMessagingStateError.writeFailed }
            try write(attribution, to: attributionRow, db: db, key: key, maximum: 2048)
        }
        if let archive = change.archive {
            let row = try archiveRow(archive.id)
            guard archive.value.valid else { throw PrivateMessagingStateError.writeFailed }
            if let previous: History = try read(row, db: db, key: key, maximum: Self.maximumArchiveBytes) {
                guard previous == archive.value else { throw PrivateMessagingStateError.identityChanged }
            } else {
                try write(archive.value, to: row, db: db, key: key, maximum: Self.maximumArchiveBytes)
            }
        }
    }

    private func snapshot(_ db: OpaquePointer, key: SymmetricKey) throws -> Snapshot {
        guard let device: Device = try read("device", db: db, key: key, maximum: Self.maximumStateBytes),
              device.owner == owner, device.valid
        else { throw PrivateMessagingStateError.readFailed }
        let peer: Peer?
        if let peerRow { peer = try read(peerRow, db: db, key: key, maximum: Self.maximumStateBytes) }
        else { peer = nil }
        let attribution: String?
        if let attributionRow { attribution = try read(attributionRow, db: db, key: key, maximum: 2048) }
        else { attribution = nil }
        guard peer.map({ $0.valid(localID: device.id) && $0.trust.device.conversation == conversation }) ?? true,
              attribution.map(Self.validAttribution) ?? true
        else { throw PrivateMessagingStateError.readFailed }
        return .init(device: device, peer: peer, attribution: attribution)
    }

    private static func validAttribution(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 256 &&
            !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private func archiveRow(_ id: String) throws -> String {
        guard let conversation, PrivateMessagingCredential.validHex(id) else { throw PrivateMessagingStateError.readFailed }
        return "history/" + PrivateMessagingOwner.digest([conversation, id])
    }

    private func vaultExists(_ db: OpaquePointer) throws -> Bool {
        let query = try statement("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='vault'", db: db)
        defer { sqlite3_finalize(query) }
        let status = sqlite3_step(query)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { throw PrivateMessagingStateError.readFailed }
        return status == SQLITE_ROW
    }

    private func existing() throws -> (db: OpaquePointer, key: SymmetricKey)? {
        let key = try savedKey()
        guard FileManager.default.fileExists(atPath: file.path) else {
            if key?.initializing == false { throw PrivateMessagingStateError.readFailed }
            return nil
        }
        let db = try connect(flags: SQLITE_OPEN_READWRITE)
        do {
            guard try vaultExists(db) else {
                if key?.initializing == false { throw PrivateMessagingStateError.readFailed }
                sqlite3_close(db)
                return nil
            }
            guard let key else { throw PrivateMessagingStateError.readFailed }
            if key.initializing {
                _ = try snapshot(db, key: key.value)
                try finishInitialization(key.value)
            }
            return (db, key.value)
        } catch { sqlite3_close(db); throw error }
    }

    private func create() throws -> (db: OpaquePointer, key: SymmetricKey) {
        let saved = try savedKey()
        guard saved?.initializing != false else { throw PrivateMessagingStateError.writeFailed }
        if !FileManager.default.fileExists(atPath: file.path) {
            let descriptor = file.path.withCString { open($0, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR, 0o600) }
            guard descriptor >= 0 else { throw PrivateMessagingStateError.writeFailed }
            close(descriptor)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete],
                                              ofItemAtPath: file.path)
        let db = try connect(flags: SQLITE_OPEN_READWRITE)
        do {
            guard try !vaultExists(db) else { throw PrivateMessagingStateError.writeFailed }
            if let saved { return (db, saved.value) }
            let key = WrappingKey(value: SymmetricKey(size: .bits256), initializing: true)
            var item = scope.query(service: service, account: owner.storageKey)
            item[kSecValueData as String] = key.bytes
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw PrivateMessagingStateError.writeFailed }
            return (db, key.value)
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    private func finishInitialization(_ key: SymmetricKey) throws {
        // Finishing this transition comes before returning any device state.
        // An interrupted empty vault is reusable; a missing initialized vault fails closed.
        let query = scope.query(service: service, account: owner.storageKey)
        let attributes = [kSecValueData as String: WrappingKey(value: key, initializing: false).bytes]
        guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess
        else { throw PrivateMessagingStateError.writeFailed }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        var excludedDirectory = directory
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try excludedDirectory.setResourceValues(options)
        try Task.checkCancellation()
    }

    private func connect(flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(file.path, &handle, flags | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw PrivateMessagingStateError.readFailed
        }
        do {
            try execute("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA temp_store=MEMORY; PRAGMA trusted_schema=OFF", db: db)
            return db
        } catch { sqlite3_close(db); throw error }
    }

    private func execute(_ sql: String, db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw PrivateMessagingStateError.writeFailed }
    }

    private func statement(_ sql: String, db: OpaquePointer) throws -> OpaquePointer {
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result
        else { throw PrivateMessagingStateError.readFailed }
        return result
    }

    private func read<Value: Decodable>(_ row: String, db: OpaquePointer,
                                         key: SymmetricKey, maximum: Int) throws -> Value? {
        let query = try statement("SELECT sealed FROM vault WHERE row = ?1", db: db)
        defer { sqlite3_finalize(query) }
        return try row.withCString { name in
            guard sqlite3_bind_text(query, 1, name, -1, nil) == SQLITE_OK else { throw PrivateMessagingStateError.readFailed }
            defer { sqlite3_clear_bindings(query) }
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW, let blob = sqlite3_column_blob(query, 0)
            else { throw PrivateMessagingStateError.readFailed }
            let count = Int(sqlite3_column_bytes(query, 0))
            guard (28...(maximum + 28)).contains(count) else { throw PrivateMessagingStateError.readFailed }
            let box = try AES.GCM.SealedBox(combined: Data(bytes: blob, count: count))
            let plaintext = try AES.GCM.open(box, using: key, authenticating: context(row))
            return try JSONDecoder().decode(Value.self, from: plaintext)
        }
    }

    private func write<Value: Encodable>(_ model: Value, to row: String, db: OpaquePointer,
                                          key: SymmetricKey, maximum: Int) throws {
        let plaintext = try JSONEncoder().encode(model)
        guard plaintext.count <= maximum,
              let ciphertext = try AES.GCM.seal(plaintext, using: key, authenticating: context(row)).combined
        else { throw PrivateMessagingStateError.writeFailed }
        let query = try statement("INSERT INTO vault(row, sealed) VALUES(?1, ?2) ON CONFLICT(row) DO UPDATE SET sealed=excluded.sealed",
                                  db: db)
        defer { sqlite3_finalize(query) }
        try row.withCString { name in
            try ciphertext.withUnsafeBytes { bytes in
                defer { sqlite3_clear_bindings(query) }
                guard sqlite3_bind_text(query, 1, name, -1, nil) == SQLITE_OK,
                      sqlite3_bind_blob64(query, 2, bytes.baseAddress, UInt64(bytes.count), nil) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE
                else { throw PrivateMessagingStateError.writeFailed }
            }
        }
    }

    private func context(_ row: String) -> Data { Data("\(service)/\(owner.storageKey)/\(row)".utf8) }

    private func savedKey() throws -> WrappingKey? {
        var query = scope.query(service: service, account: owner.storageKey)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            if bytes.count == 32 { return .init(value: SymmetricKey(data: bytes), initializing: false) }
            if bytes.count == 33, let phase = bytes.first, phase <= 1 {
                return .init(value: SymmetricKey(data: bytes.dropFirst()), initializing: phase == 0)
            }
        }
        guard status == errSecItemNotFound else { throw PrivateMessagingStateError.readFailed }
        return nil
    }
}
