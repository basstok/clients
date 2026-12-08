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

    struct BoundLogin: Codable, Sendable {
        let proposal: PrivateMessagingInstallationProposal
        let previousCredentialID: String?
        var credential: PrivateMessagingCredential?
        var inventoryBeforeIssue: Set<String>?
        var confirmed: Bool = false

        var valid: Bool {
            proposal.valid && (previousCredentialID.map(PrivateMessagingCredential.validHex) ?? true) &&
                (proposal.previous != nil || previousCredentialID == nil) &&
                (credential.map(\.valid) ?? true) &&
                (inventoryBeforeIssue.map {
                    $0.count <= PrivateMessagingCredential.maximumActive && $0.allSatisfy(PrivateMessagingCredential.validHex)
                } ?? true) &&
                ((credential == nil) == (inventoryBeforeIssue != nil)) && (!confirmed || credential != nil)
        }
    }

    struct Device: Codable, Sendable {
        let owner: PrivateMessagingOwner
        let id: UInt32
        var keys: Data
        var login: PrivateMessagingCredential?
        var credentialInventoryBeforeIssue: Set<String>?
        var published: Bool
        var boundLogin: BoundLogin? = nil
        var displacedCredentialID: String? = nil

        static func fresh(for owner: PrivateMessagingOwner) throws -> Self {
            try .init(owner: owner, id: .random(in: 1...UInt32(Int32.max)),
                      keys: PrivateMessagingCrypto().snapshot(device: true), login: nil,
                      credentialInventoryBeforeIssue: nil, published: false)
        }

        var valid: Bool {
            owner.valid && id > 0 && (1...Int(BasstokOmemoMaxState)).contains(keys.count) &&
                (login.map(\.valid) ?? true) &&
                (credentialInventoryBeforeIssue.map {
                    $0.count <= PrivateMessagingCredential.maximumActive && $0.allSatisfy(PrivateMessagingCredential.validHex)
                } ?? true) &&
                !(login != nil && credentialInventoryBeforeIssue != nil) &&
                (boundLogin.map { $0.valid && $0.proposal.device.id == id } ?? true) &&
                (displacedCredentialID.map {
                    published && PrivateMessagingCredential.validHex($0) && $0 != boundLogin?.credential?.id
                } ?? true)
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
        var portable: PrivateMessagingRecovery.Row? = nil

        init(body: String?, envelope: PrivateMessagingEnvelope, portable: PrivateMessagingRecovery.Row? = nil) throws {
            self.body = body
            envelopeDigest = try Self.digest(envelope)
            self.portable = portable
        }

        var valid: Bool {
            envelopeDigest.count == 32 &&
                (portable.map { $0.body == body } ?? true) &&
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

    struct BackupBatch: Sendable {
        let rows: [PrivateMessagingRecovery.Row]
        let through: UInt64
    }

    struct Change<Result: Sendable>: Sendable {
        let result: Result
        var archive: ArchivedWrite?
    }


    struct RoomCreation: Equatable, Sendable {
        let intent: String
        let requestID: String

        var valid: Bool {
            PrivateMessagingCredential.validHex(intent) && PrivateMessagingRoomLocator.validID(requestID)
        }
    }

    struct RoomTarget: Sendable {
        let identity: PrivateMessagingDeviceIdentity
        let bundle: PrivateMessagingBundle
    }

    struct RoomReview: Equatable, Sendable {
        let identity: PrivateMessagingDeviceIdentity
        let preceding: PrivateMessagingDeviceIdentity
        var binding: String { identity.binding }
    }

    struct RoomReviewRequired: Error, Sendable { let devices: [RoomReview] }

    struct RoomSend: Codable, Equatable, Sendable {
        let origin: UUID
        let revision: String
        let devicesSHA256: String
        let envelope: PrivateMessagingEnvelope

        var originID: String { origin.uuidString.lowercased() }
        var nick: String { "basstok-" + originID.replacingOccurrences(of: "-", with: "") }
        var valid: Bool {
            PrivateMessagingRecovery.decimal(revision).map { $0 > 0 } == true &&
                PrivateMessagingCredential.validHex(devicesSHA256) && envelope.validForRoom &&
                envelope.keys.map(\.device) == envelope.keys.map(\.device).sorted()
        }
    }

    struct RoomStatus: Sendable {
        let pending: RoomSend?
        let draft: String?
        let after: String?
    }

    private struct RoomHistory: Codable {
        let sender: String
        let text: History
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
    private static let recoveryBackupRow = "recovery/backup"
    private static let recoveryClearRow = "recovery/clear"
    private static let recoveryKeyRow = "recovery/key"
    private static let automaticRecoveryRow = "recovery/automatic"
    private static let recoveryRestoreRow = "recovery/restore"
    private static let recoverySequenceRow = "recovery/sequence"
    private static let recoveryPublicationPositionRow = "recovery/publication-position"
    private static let roomCreationPrefix = "room-creation/"
    private static let persistenceLock = NSLock()

    nonisolated var recoveryKeychain: PrivateMessagingRecovery.Keychain { .init(scope: scope, owner: owner) }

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

    func recoveredHistory(_ observed: PrivateMessagingRecovery.ArchiveEvidence) throws -> PrivateMessagingRecovery.Row? {
        try Self.persistenceLock.withLock {
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            return try recoveredHistory(conversation: observed.conversation, archive: observed.archive, db: pair.db, key: pair.key)
        }
    }

    private func recoveredHistory(conversation: String, archive: String, db: OpaquePointer,
                                  key: SymmetricKey) throws -> PrivateMessagingRecovery.Row? {
        let value: PrivateMessagingRecovery.Row? = try read(Self.recoveredRow(conversation, archive), db: db,
                                                            key: key, maximum: Self.maximumArchiveBytes)
        guard value.map({ $0.valid(for: owner.member) && $0.conversation == conversation && $0.archive == archive }) ?? true
        else { throw PrivateMessagingStateError.readFailed }
        return value
    }

    private func ownerVault<Result: Sendable>(_ operation: (OpaquePointer, SymmetricKey) throws -> Result) throws -> Result {
        try Self.persistenceLock.withLock {
            guard conversation == nil, let pair = try existing() else { throw PrivateMessagingStateError.unavailable }
            defer { sqlite3_close(pair.db) }
            return try operation(pair.db, pair.key)
        }
    }

    func automaticRecoveryPreference() throws -> PrivateMessagingRecovery.AutomaticPreference? {
        try Self.persistenceLock.withLock {
            guard conversation == nil else { throw PrivateMessagingStateError.unavailable }
            if try fileIsAbsent() { return nil }
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            return try read(Self.automaticRecoveryRow, db: pair.db, key: pair.key, maximum: 64)
        }
    }

    func automaticRecoveryEnabled() throws -> Bool { try automaticRecoveryPreference()?.enabled == true }

    func setAutomaticRecovery(_ enabled: Bool, emptyRevision: String? = nil) throws {
        try ownerVault { db, key in
            let preference = PrivateMessagingRecovery.AutomaticPreference(enabled: enabled, emptyRevision: emptyRevision)
            try write(preference, to: Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
        }
    }

    func adoptAutomaticRecovery() throws {
        try ownerVault { db, key in
            let preference: PrivateMessagingRecovery.AutomaticPreference? =
                try read(Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
            if preference == nil {
                try write(PrivateMessagingRecovery.AutomaticPreference(enabled: true),
                          to: Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
            }
        }
    }

    func automaticRecoveryNeedsWork() throws -> Bool {
        guard try automaticRecoveryEnabled() else { return false }
        return try ownerVault { db, key in
            let preference: PrivateMessagingRecovery.AutomaticPreference? =
                try read(Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
            guard preference?.enabled == true else { return false }
            let backup = try recoveryBackup(db: db, key: key)
            if backup?.pending != nil { return true }
            if let backup, backup.publishedThrough > 0,
               try recoveryKeychain.load(epoch: backup.epoch, keyID: backup.keyID) == nil { return true }
            let latest: UInt64 = try read(Self.recoverySequenceRow, db: db, key: key, maximum: 512) ?? 0
            if preference?.emptyRevision != nil, latest > 0 { return true }
            return latest > (backup?.publishedThrough ?? 0)
        }
    }

    func recoveryBackup() throws -> PrivateMessagingRecovery.BackupState? {
        try Self.persistenceLock.withLock {
            guard conversation == nil else { throw PrivateMessagingStateError.unavailable }
            if try fileIsAbsent() { return nil }
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            return try recoveryBackup(db: pair.db, key: pair.key)
        }
    }

    private func recoveryBackup(db: OpaquePointer, key: SymmetricKey) throws -> PrivateMessagingRecovery.BackupState? {
        let value: PrivateMessagingRecovery.BackupState? = try read(Self.recoveryBackupRow, db: db, key: key,
                                                                    maximum: Self.maximumArchiveBytes)
        guard value.map(\.valid) ?? true else { throw PrivateMessagingStateError.readFailed }
        return value
    }

    func savedRecoveryKey(epoch: String, keyID: String) throws -> SymmetricKey? {
        try Self.persistenceLock.withLock {
            guard conversation == nil else { throw PrivateMessagingStateError.unavailable }
            if try fileIsAbsent() { return nil }
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            guard let saved = try recoveryKey(db: pair.db, key: pair.key) else { return nil }
            return saved.epoch == epoch && saved.keyID == keyID ? saved.key : nil
        }
    }

    private func recoveryKey(db: OpaquePointer, key: SymmetricKey) throws -> PrivateMessagingRecovery.LocalKey? {
        let saved: PrivateMessagingRecovery.LocalKey? = try read(Self.recoveryKeyRow, db: db, key: key, maximum: 512)
        guard saved.map(\.valid) ?? true else { throw PrivateMessagingStateError.readFailed }
        return saved
    }

    func pendingRecoveryClear() throws -> PrivateMessagingRecovery.PendingClear? {
        try Self.persistenceLock.withLock {
            guard conversation == nil else { throw PrivateMessagingStateError.unavailable }
            if try fileIsAbsent() { return nil }
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            return try pendingRecoveryClear(db: pair.db, key: pair.key)
        }
    }

    private func pendingRecoveryClear(db: OpaquePointer, key: SymmetricKey) throws -> PrivateMessagingRecovery.PendingClear? {
        let clear: PrivateMessagingRecovery.PendingClear? = try read(Self.recoveryClearRow, db: db, key: key, maximum: 512)
        guard clear.map(\.valid) ?? true else { throw PrivateMessagingStateError.readFailed }
        return clear
    }

    func stageRecoveryClear(_ proposed: PrivateMessagingRecovery.PendingClear) throws -> PrivateMessagingRecovery.PendingClear {
        try ownerVault { db, key in
            try transaction(db) {
                guard proposed.valid else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                if let pending = try pendingRecoveryClear(db: db, key: key), pending.sameSelection(as: proposed) {
                    return pending
                }
                try write(PrivateMessagingRecovery.AutomaticPreference(enabled: false),
                          to: Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
                try write(proposed, to: Self.recoveryClearRow, db: db, key: key, maximum: 512)
                return proposed
            }
        }
    }

    func finishRecoveryClear(_ pending: PrivateMessagingRecovery.PendingClear) throws {
        try ownerVault { db, key in
            try transaction(db) {
                guard try pendingRecoveryClear(db: db, key: key) == pending
                else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                if let saved = try recoveryKey(db: db, key: key),
                   saved.epoch == pending.epoch && saved.keyID == pending.keyID {
                    try erase(Self.recoveryKeyRow, db: db)
                }
                try erase(Self.recoveryClearRow, db: db)
            }
        }
    }

    func stageRecoveryBackup(_ value: PrivateMessagingRecovery.BackupState,
                             replacing previous: PrivateMessagingRecovery.BackupState?,
                             securing localKey: PrivateMessagingRecovery.LocalKey) throws {
        guard value.pending != nil else { throw PrivateMessagingRecovery.Failure.invalidSegment }
        try saveRecoveryBackup(value, replacing: previous, securing: localKey)
    }

    private func saveRecoveryBackup(_ value: PrivateMessagingRecovery.BackupState,
                                    replacing previous: PrivateMessagingRecovery.BackupState?,
                                    securing localKey: PrivateMessagingRecovery.LocalKey? = nil,
                                    consuming consentRevision: String? = nil) throws {
        try ownerVault { db, key in
            try transaction(db) {
                guard value.valid, try recoveryBackup(db: db, key: key) == previous
                else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                if let localKey {
                    try storeRecoveryKey(localKey, epoch: value.epoch, keyID: value.keyID, digest: value.keyDigest,
                                         db: db, key: key)
                }
                try write(value, to: Self.recoveryBackupRow, db: db, key: key, maximum: Self.maximumArchiveBytes)
                try erase(Self.recoveryPublicationPositionRow, db: db)
                if let consentRevision {
                    let preference: PrivateMessagingRecovery.AutomaticPreference? =
                        try read(Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
                    if let preference, preference.emptyRevision == consentRevision {
                        try write(PrivateMessagingRecovery.AutomaticPreference(enabled: preference.enabled),
                                  to: Self.automaticRecoveryRow, db: db, key: key, maximum: 64)
                    }
                }
            }
        }
    }

    func confirmRecoveryPublication(backup: PrivateMessagingRecovery.BackupState) throws {
        guard let pending = backup.pending else { throw PrivateMessagingRecovery.Failure.invalidSegment }
        var confirmed = backup
        confirmed.publishedThrough = pending.through
        confirmed.pending = nil
        // The exact restart revision can only seed this initial segment.
        try saveRecoveryBackup(confirmed, replacing: backup, consuming: pending.revision)
    }

    func discardStagedRecoveryBackup(_ previous: PrivateMessagingRecovery.BackupState) throws {
        try ownerVault { db, key in
            try transaction(db) {
                guard previous.pending != nil, try recoveryBackup(db: db, key: key) == previous
                else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                if let saved = try recoveryKey(db: db, key: key),
                   saved.epoch == previous.epoch && saved.keyID == previous.keyID {
                    try erase(Self.recoveryKeyRow, db: db)
                }
                try erase(Self.recoveryBackupRow, db: db)
                try erase(Self.recoveryPublicationPositionRow, db: db)
            }
        }
    }

    func recoveryPublicationPosition() throws -> PrivateMessagingRecovery.RestorePosition? {
        try ownerVault { db, key in try recoveryPosition(Self.recoveryPublicationPositionRow, db: db, key: key) }
    }

    func saveRecoveryPublicationPosition(_ next: PrivateMessagingRecovery.RestorePosition,
                                         replacing previous: PrivateMessagingRecovery.RestorePosition?) throws {
        try ownerVault { db, key in
            try transaction(db) {
                guard next.valid, try recoveryPosition(Self.recoveryPublicationPositionRow, db: db, key: key) == previous
                else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                try write(next, to: Self.recoveryPublicationPositionRow, db: db, key: key, maximum: Self.maximumArchiveBytes)
            }
        }
    }

    func recoveryCandidates(after sequence: UInt64) throws -> BackupBatch? {
        try ownerVault { db, key in
            let query = try statement("""
                SELECT row FROM vault WHERE row > ?1 AND row < 'backup0' ORDER BY row
                LIMIT \(PrivateMessagingRecovery.maximumRows)
                """, db: db)
            defer { sqlite3_finalize(query) }
            let start = Self.backupRow(sequence)
            return try start.withCString { text in
                guard sqlite3_bind_text(query, 1, text, -1, nil) == SQLITE_OK else { throw PrivateMessagingStateError.readFailed }
                defer { sqlite3_clear_bindings(query) }
                var index = sequence
                var rows: [PrivateMessagingRecovery.Row] = []
                var bytes = 0
                while true {
                    let status = sqlite3_step(query)
                    if status == SQLITE_DONE { break }
                    guard status == SQLITE_ROW, index != UInt64.max, let column = sqlite3_column_text(query, 0)
                    else { throw PrivateMessagingStateError.readFailed }
                    let coordinate = String(cString: column)
                    guard coordinate == Self.backupRow(index + 1),
                          let row: PrivateMessagingRecovery.Row = try read(coordinate, db: db, key: key,
                                                                          maximum: Self.maximumArchiveBytes),
                          row.valid(for: owner.member) else { throw PrivateMessagingStateError.readFailed }
                    let size = PrivateMessagingRecovery.fields(row.fields()).count
                    let countSize = String(rows.count + 1).utf8.count + 2
                    if bytes + countSize + size > PrivateMessagingRecovery.maximumPlaintextBytes {
                        guard !rows.isEmpty else { throw PrivateMessagingRecovery.Failure.invalidSegment }
                        break
                    }
                    bytes += size
                    rows.append(row)
                    index += 1
                }
                return rows.isEmpty ? nil : .init(rows: rows, through: index)
            }
        }
    }

    func hasRecoveryCandidates(after sequence: UInt64) throws -> Bool {
        try ownerVault { db, key in
            let latest: UInt64 = try read(Self.recoverySequenceRow, db: db, key: key, maximum: 512) ?? 0
            guard latest >= sequence else { throw PrivateMessagingStateError.readFailed }
            return latest > sequence
        }
    }

    func recoveryPosition() throws -> PrivateMessagingRecovery.RestorePosition? {
        try Self.persistenceLock.withLock {
            guard conversation == nil else { throw PrivateMessagingStateError.unavailable }
            if try fileIsAbsent() { return nil }
            guard let pair = try existing() else { return nil }
            defer { sqlite3_close(pair.db) }
            return try recoveryPosition(Self.recoveryRestoreRow, db: pair.db, key: pair.key)
        }
    }

    private func recoveryPosition(_ row: String, db: OpaquePointer, key: SymmetricKey) throws
            -> PrivateMessagingRecovery.RestorePosition? {
        let value: PrivateMessagingRecovery.RestorePosition? = try read(row, db: db, key: key, maximum: Self.maximumArchiveBytes)
        guard value.map(\.valid) ?? true else { throw PrivateMessagingStateError.readFailed }
        return value
    }

    func importRecovery(_ authenticated: PrivateMessagingRecovery.AuthenticatedSegment,
                        advancing next: PrivateMessagingRecovery.RestorePosition,
                        from previous: PrivateMessagingRecovery.RestorePosition?,
                        securing localKey: PrivateMessagingRecovery.LocalKey) throws {
        try Self.persistenceLock.withLock {
            guard conversation == nil, authenticated.owner == owner, next.valid
            else { throw PrivateMessagingRecovery.Failure.selectionChanged }
            guard localKey.valid, localKey.epoch == next.epoch, localKey.keyID == next.keyID,
                  PrivateMessagingRecovery.keyDigest(localKey.key) == next.keyDigest
            else { throw PrivateMessagingRecovery.Failure.invalidKey }
            try Task.checkCancellation()
            if try fileIsAbsent() {
                guard previous == nil else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                if let saved = try savedKey(), !saved.initializing {
                    // An authenticated backup can recreate an absent vault after app deletion.
                    // Any existing vault stays on its original wrapping key.
                    try prepareDirectory()
                    guard try fileIsAbsent(), try sidecarsAreAbsent()
                    else { throw PrivateMessagingStateError.readFailed }
                    let key = WrappingKey(value: SymmetricKey(size: .bits256), initializing: true)
                    try updateWrappingKey(key)
                }
            }
            if let pair = try existing() {
                defer { sqlite3_close(pair.db) }
                try transaction(pair.db) {
                    try storeRecovery(authenticated.rows, advancing: next, from: previous,
                                      securing: localKey, db: pair.db, key: pair.key)
                }
            } else {
                guard previous == nil else { throw PrivateMessagingRecovery.Failure.selectionChanged }
                let initial = try Snapshot(device: .fresh(for: owner), peer: nil, attribution: nil)
                try initializeVault { db, key in
                    try save(initial, change: Change(result: ()), db: db, key: key)
                    try storeRecovery(authenticated.rows, advancing: next, from: nil, securing: localKey, db: db, key: key)
                }
            }
        }
    }

    private func storeRecovery(_ rows: [PrivateMessagingRecovery.Row], advancing next: PrivateMessagingRecovery.RestorePosition,
                               from previous: PrivateMessagingRecovery.RestorePosition?,
                               securing localKey: PrivateMessagingRecovery.LocalKey,
                               db: OpaquePointer, key: SymmetricKey) throws {
        guard try recoveryPosition(Self.recoveryRestoreRow, db: db, key: key) == previous
        else { throw PrivateMessagingRecovery.Failure.selectionChanged }
        try storeRecoveryKey(localKey, epoch: next.epoch, keyID: next.keyID, digest: next.keyDigest, db: db, key: key)
        for row in rows {
            let coordinate = Self.recoveredRow(row.conversation, row.archive)
            if let existing = try recoveredHistory(conversation: row.conversation, archive: row.archive, db: db, key: key) {
                guard existing == row else { throw PrivateMessagingRecovery.Failure.conflictingHistory }
            } else {
                try write(row, to: coordinate, db: db, key: key, maximum: Self.maximumArchiveBytes)
            }
        }
        try write(next, to: Self.recoveryRestoreRow, db: db, key: key, maximum: Self.maximumArchiveBytes)
    }

    private func storeRecoveryKey(_ localKey: PrivateMessagingRecovery.LocalKey, epoch: String, keyID: String,
                                  digest: String, db: OpaquePointer, key: SymmetricKey) throws {
        guard localKey.valid, localKey.epoch == epoch, localKey.keyID == keyID,
              PrivateMessagingRecovery.keyDigest(localKey.key) == digest
        else { throw PrivateMessagingRecovery.Failure.invalidKey }
        if try recoveryKey(db: db, key: key) == localKey { return }
        try write(localKey, to: Self.recoveryKeyRow, db: db, key: key, maximum: 512)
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
            try initializeVault { db, key in
                try save(current, change: change, db: db, key: key)
            }
            return change.result
        }
    }

    private func initializeVault(_ operation: (OpaquePointer, SymmetricKey) throws -> Void) throws {
        try prepareDirectory()
        let pair = try create()
        defer { sqlite3_close(pair.db) }
        try transaction(pair.db) {
            try execute("CREATE TABLE vault (row TEXT PRIMARY KEY, sealed BLOB NOT NULL) WITHOUT ROWID", db: pair.db)
            try operation(pair.db, pair.key)
        }
        try finishInitialization(pair.key)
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

    func prepareRoomCreation(intent: String) throws -> RoomCreation {
        guard PrivateMessagingCredential.validHex(intent) else { throw PrivateMessagingStateError.writeFailed }
        return try Self.persistenceLock.withLock {
            guard let pair = try existing() else { throw PrivateMessagingStateError.unavailable }
            defer { sqlite3_close(pair.db) }
            return try transaction(pair.db) {
                if let saved = try roomCreation(intent: intent, db: pair.db, key: pair.key) { return saved }
                let selected = RoomCreation(intent: intent, requestID: UUID().uuidString.lowercased())
                try write(selected.requestID, to: Self.roomCreationPrefix + intent, db: pair.db, key: pair.key, maximum: 64)
                return selected
            }
        }
    }

    func finishRoomCreation(_ selected: RoomCreation) throws {
        guard selected.valid else { throw PrivateMessagingStateError.writeFailed }
        try Self.persistenceLock.withLock {
            guard let pair = try existing() else { throw PrivateMessagingStateError.unavailable }
            defer { sqlite3_close(pair.db) }
            try transaction(pair.db) {
                if try roomCreation(intent: selected.intent, db: pair.db, key: pair.key) == selected {
                    try erase(Self.roomCreationPrefix + selected.intent, db: pair.db)
                }
            }
        }
    }

    private func roomCreation(intent: String, db: OpaquePointer, key: SymmetricKey) throws -> RoomCreation? {
        guard let requestID: String = try read(Self.roomCreationPrefix + intent, db: db, key: key, maximum: 64)
        else { return nil }
        let selection = RoomCreation(intent: intent, requestID: requestID)
        guard selection.valid else { throw PrivateMessagingStateError.readFailed }
        return selection
    }

    func roomStatus(_ room: PrivateMessagingRoomLocator) throws -> RoomStatus {
        try withRoom(room) { db, key, device, scope in
            let pending: RoomSend? = try read(scope + "/pending", db: db, key: key, maximum: Self.maximumArchiveBytes)
            let draft: String? = try read(scope + "/draft", db: db, key: key, maximum: Self.maximumArchiveBytes)
            let after: String? = try read(scope + "/after", db: db, key: key, maximum: 512)
            guard pending.map({ $0.valid && $0.envelope.senderDevice == device.id && draft != nil }) ?? true,
                  after.map(PrivateMessagingCredential.validHex) ?? true
            else { throw PrivateMessagingStateError.readFailed }
            return .init(pending: pending, draft: draft, after: after)
        }
    }

    func roomReviews(_ room: PrivateMessagingRoomLocator, targets: [RoomTarget],
                     approved: Set<String>) throws -> [RoomReview] {
        try withRoom(room) { db, key, device, _ in
            try targets.compactMap { target in
                guard let prior = try roomPeer(target.identity, local: device.id, db: db, key: key),
                      prior.trust.device != target.identity, !approved.contains(target.identity.binding)
                else { return nil }
                return .init(identity: target.identity, preceding: prior.trust.device)
            }
        }
    }

    func stageRoomSend(_ room: PrivateMessagingRoomLocator, revision: String, targets: [RoomTarget],
                       approved: Set<String>, body: String) throws -> RoomSend {
        try withRoom(room) { db, key, device, scope in
            let ids = targets.map(\.identity.device)
            let existing: RoomSend? = try read(scope + "/pending", db: db, key: key, maximum: Self.maximumArchiveBytes)
            guard existing == nil, !targets.isEmpty, targets.count < PrivateMessagingEnvelope.maximumRoomDevices,
                  ids == ids.sorted(), Set(ids).count == ids.count, !ids.contains(device.id),
                  PrivateMessagingRecovery.decimal(revision).map({ $0 > 0 }) == true
            else { throw PrivateMessagingStateError.writeFailed }

            let selected = try targets.map { target in
                (target: target, stored: try roomPeer(target.identity, local: device.id, db: db, key: key))
            }
            let reviews = selected.compactMap { value -> RoomReview? in
                guard let previous = value.stored, previous.trust.device != value.target.identity,
                      !approved.contains(value.target.identity.binding) else { return nil }
                return .init(identity: value.target.identity, preceding: previous.trust.device)
            }
            guard reviews.isEmpty else { throw RoomReviewRequired(devices: reviews) }
            let payload = try PrivateMessagingGroupPayload(body)
            var wraps: [PrivateMessagingEnvelope.Key] = []
            for (target, stored) in selected {
                let identity = target.identity
                let exact = stored.flatMap { $0.trust.device == identity ? $0 : nil }
                if let stored, stored.trust.device.device == identity.device, stored.trust.device != identity {
                    // The old row can own a direct receipt or response. Keep it
                    // until the existing exact-device review has reconciled it.
                    guard stored.pending == nil, stored.heartbeat == nil else {
                        throw PrivateMessagingSession.Failure.earlierSubmission
                    }
                }
                var peer = exact ?? Peer(trust: .init(device: identity,
                    status: approved.contains(identity.binding) ? .verified : .remembered),
                    ratchet: Data(), pending: nil, heartbeat: nil)
                guard peer.pending == nil, peer.heartbeat == nil else {
                    throw PrivateMessagingSession.Failure.earlierSubmission
                }
                let crypto = try PrivateMessagingCrypto(keys: device.keys, ratchet: peer.ratchet)
                try wraps.append(crypto.wrap(payload, peer: identity, bundle: target.bundle))
                peer.ratchet = try crypto.snapshot(device: false)
                if approved.contains(identity.binding) { peer.trust = .init(device: identity, status: .verified) }
                try saveRoomPeer(peer, local: device.id, db: db, key: key)
            }
            let envelope = PrivateMessagingEnvelope(senderDevice: device.id,
                initializationVector: payload.iv.base64EncodedString(), keys: wraps,
                ciphertext: payload.ciphertext.base64EncodedString())
            let current = try PrivateMessagingCrypto(keys: device.keys).bundle()
            let sender = PrivateMessagingDeviceIdentity(recipient: owner.member, jid: owner.jid,
                device: device.id, identityKey: current.identity)
            let host = String(owner.jid.split(separator: "@")[1])
            let deviceSet = try privateMessagingRoomDeviceSetDigest(targets.map(\.identity) + [sender], host: host)
            let pending = RoomSend(origin: UUID(), revision: revision, devicesSHA256: deviceSet, envelope: envelope)
            guard pending.valid else { throw PrivateMessagingStateError.writeFailed }
            try write(pending, to: scope + "/pending", db: db, key: key, maximum: Self.maximumArchiveBytes)
            try write(body, to: scope + "/draft", db: db, key: key, maximum: Self.maximumArchiveBytes)
            return pending
        }
    }

    func finishRoomSend(_ room: PrivateMessagingRoomLocator, selected: RoomSend, archive: String?) throws {
        try withRoom(room) { db, key, device, scope in
            let pending: RoomSend? = try read(scope + "/pending", db: db, key: key, maximum: Self.maximumArchiveBytes)
            guard pending == selected, selected.valid, selected.envelope.senderDevice == device.id
            else { throw PrivateMessagingStateError.writeFailed }
            if let archive {
                guard let draft: String = try read(scope + "/draft", db: db, key: key, maximum: Self.maximumArchiveBytes)
                else { throw PrivateMessagingStateError.readFailed }
                let retained = RoomHistory(sender: owner.jid, text: try History(body: draft, envelope: selected.envelope))
                try saveRoomHistory(retained, archive: archive, scope: scope, db: db, key: key)
                try erase(scope + "/draft", db: db)
            }
            try erase(scope + "/pending", db: db)
        }
    }

    func roomBody(_ room: PrivateMessagingRoomLocator, row: PrivateMessagingWire.ArchiveRow) throws -> String? {
        try withRoom(room) { db, key, _, scope in
            let path = try roomArchivePath(scope: scope, archive: row.id)
            guard let retained: RoomHistory = try read(path, db: db, key: key, maximum: Self.maximumArchiveBytes)
            else { return nil }
            guard retained.sender == row.from, retained.text.valid, try retained.text.matches(row.envelope)
            else { throw PrivateMessagingStateError.identityChanged }
            return retained.text.body
        }
    }

    func rememberRoomMembers(_ room: PrivateMessagingRoomLocator, members: [PrivateMessagingRoom.Participant]) throws {
        try withRoom(room) { db, key, _, scope in
            for member in members {
                let path = roomMemberPath(scope: scope, jid: member.jid)
                if let before: MemberIdentity = try read(path, db: db, key: key, maximum: 2048) {
                    guard before == member.member else { throw PrivateMessagingStateError.identityChanged }
                } else {
                    try write(member.member, to: path, db: db, key: key, maximum: 2048)
                }
            }
        }
    }

    func roomPeerIdentity(_ room: PrivateMessagingRoomLocator, jid: String, device: UInt32) throws
        -> PrivateMessagingDeviceIdentity? {
        try withRoom(room) { db, key, local, scope in
            guard let member: MemberIdentity = try read(roomMemberPath(scope: scope, jid: jid),
                                                           db: db, key: key, maximum: 2048)
            else { return nil }
            let conversation = PrivateMessagingDeviceIdentity.conversation(member, jid: jid)
            let selected = try readPeer("peer/" + conversation + "/" + String(device), local: local.id,
                                        conversation: conversation, db: db, key: key)
            let previous = try selected ?? readPeer("peer/" + conversation, local: local.id,
                                                    conversation: conversation, db: db, key: key)
            return previous?.trust.device.device == device ? previous?.trust.device : nil
        }
    }

    func saveRoomPosition(_ room: PrivateMessagingRoomLocator, after: String) throws {
        try withRoom(room) { db, key, _, scope in
            guard PrivateMessagingCredential.validHex(after) else { throw PrivateMessagingStateError.writeFailed }
            try write(after, to: scope + "/after", db: db, key: key, maximum: 512)
        }
    }

    func roomHeartbeat(_ room: PrivateMessagingRoomLocator, peer: PrivateMessagingDeviceIdentity) throws -> Heartbeat? {
        try withRoom(room) { db, key, device, _ in
            let prior = try roomPeer(peer, local: device.id, db: db, key: key)
            return prior?.trust.device == peer ? prior?.heartbeat : nil
        }
    }

    func finishRoomHeartbeat(_ room: PrivateMessagingRoomLocator, identity: PrivateMessagingDeviceIdentity,
                             sent heartbeat: Heartbeat) throws {
        try withRoom(room) { db, key, device, _ in
            guard var peer = try roomPeer(identity, local: device.id, db: db, key: key),
                  peer.trust.device == identity, peer.heartbeat == heartbeat
            else { throw PrivateMessagingStateError.writeFailed }
            peer.heartbeat = nil
            try saveRoomPeer(peer, local: device.id, db: db, key: key)
        }
    }

    func receiveRoom(_ room: PrivateMessagingRoomLocator, row: PrivateMessagingWire.ArchiveRow,
                     identity: PrivateMessagingDeviceIdentity, approved: Set<String>) throws -> String? {
        try withRoom(room) { db, key, device, scope in
            guard identity.jid == row.from, identity.device == row.envelope.senderDevice,
                  let wrap = row.envelope.keys.first(where: { $0.device == device.id })
            else { throw PrivateMessagingStateError.readFailed }
            let previous = try roomPeer(identity, local: device.id, db: db, key: key)
            if let previous, previous.trust.device != identity {
                if !approved.contains(identity.binding) {
                    throw RoomReviewRequired(devices: [.init(identity: identity, preceding: previous.trust.device)])
                }
                if previous.trust.device.device == identity.device,
                   previous.pending != nil || previous.heartbeat != nil {
                    throw PrivateMessagingSession.Failure.earlierSubmission
                }
            }
            var peer = previous.flatMap { $0.trust.device == identity ? $0 : nil } ??
                Peer(trust: .init(device: identity, status: .remembered), ratchet: Data(), pending: nil, heartbeat: nil)
            guard peer.heartbeat == nil, !peer.ratchet.isEmpty || wrap.prekey else { return nil }
            let crypto = try PrivateMessagingCrypto(keys: device.keys, ratchet: peer.ratchet)
            let incoming: PrivateMessagingCrypto.Incoming
            do { incoming = try crypto.decrypt(row.envelope, receiver: device.id, peer: identity, room: true) }
            catch PrivateMessagingCrypto.Failure.cannotDecrypt { return nil }
            guard let body = incoming.body else { return nil }
            peer.ratchet = try crypto.snapshot(device: false)
            if approved.contains(identity.binding) { peer.trust = .init(device: identity, status: .verified) }
            peer.heartbeat = incoming.heartbeat.map { .init(incoming: row.id, envelope: $0) }
            var updated = device
            updated.keys = try crypto.snapshot(device: true)
            try write(updated, to: "device", db: db, key: key, maximum: Self.maximumStateBytes)
            try saveRoomPeer(peer, local: device.id, db: db, key: key)
            let retained = RoomHistory(sender: row.from, text: try History(body: body, envelope: row.envelope))
            try saveRoomHistory(retained, archive: row.id, scope: scope, db: db, key: key)
            return body
        }
    }

    private func withRoom<Result>(_ room: PrivateMessagingRoomLocator,
                                  _ action: (OpaquePointer, SymmetricKey, Device, String) throws -> Result) throws -> Result {
        guard room.valid else { throw PrivateMessagingStateError.unavailable }
        return try Self.persistenceLock.withLock {
            try Task.checkCancellation()
            guard let pair = try existing() else { throw PrivateMessagingStateError.unavailable }
            defer { sqlite3_close(pair.db) }
            return try transaction(pair.db) {
                guard let device = try snapshot(pair.db, key: pair.key).device
                else { throw PrivateMessagingStateError.unavailable }
                return try action(pair.db, pair.key, device, "room/" + PrivateMessagingOwner.digest([room.accountID, room.roomID]))
            }
        }
    }

    private func roomArchivePath(scope: String, archive: String) throws -> String {
        guard PrivateMessagingCredential.validHex(archive) else { throw PrivateMessagingStateError.readFailed }
        return scope + "/history/" + archive
    }

    private func roomMemberPath(scope: String, jid: String) -> String {
        scope + "/member/" + PrivateMessagingOwner.digest([jid])
    }

    private func saveRoomHistory(_ value: RoomHistory, archive: String, scope: String, db: OpaquePointer,
                                 key: SymmetricKey) throws {
        let path = try roomArchivePath(scope: scope, archive: archive)
        if let previous: RoomHistory = try read(path, db: db, key: key, maximum: Self.maximumArchiveBytes) {
            guard previous.sender == value.sender, previous.text == value.text
            else { throw PrivateMessagingStateError.identityChanged }
        } else {
            try write(value, to: path, db: db, key: key, maximum: Self.maximumArchiveBytes)
        }
    }

    private func readPeer(_ path: String, local: UInt32, conversation: String,
                          db: OpaquePointer, key: SymmetricKey) throws -> Peer? {
        let peer: Peer? = try read(path, db: db, key: key, maximum: Self.maximumStateBytes)
        guard peer.map({ $0.valid(localID: local) && $0.trust.device.conversation == conversation }) ?? true
        else { throw PrivateMessagingStateError.readFailed }
        return peer
    }

    private func roomPeer(_ identity: PrivateMessagingDeviceIdentity, local: UInt32,
                          db: OpaquePointer, key: SymmetricKey) throws -> Peer? {
        let root = "peer/" + identity.conversation
        let primary = try readPeer(root, local: local, conversation: identity.conversation, db: db, key: key)
        if primary?.trust.device.device == identity.device { return primary }
        let secondary = try readPeer(root + "/" + String(identity.device), local: local,
                                     conversation: identity.conversation, db: db, key: key)
        return secondary ?? primary
    }

    private func saveRoomPeer(_ peer: Peer, local: UInt32, db: OpaquePointer, key: SymmetricKey) throws {
        let identity = peer.trust.device
        guard peer.valid(localID: local) else { throw PrivateMessagingStateError.writeFailed }
        let root = "peer/" + identity.conversation
        let primary = try readPeer(root, local: local, conversation: identity.conversation, db: db, key: key)
        let path = primary == nil || primary?.trust.device.device == identity.device ? root : root + "/" + String(identity.device)
        try write(peer, to: path, db: db, key: key, maximum: Self.maximumStateBytes)
    }

    private func selectDirectPeer(_ identity: PrivateMessagingDeviceIdentity, previous: Peer?, local: UInt32,
                                  db: OpaquePointer, key: SymmetricKey) throws -> Peer? {
        guard let previous, previous.trust.device != identity else { return nil }
        let root = "peer/" + identity.conversation
        let old = root + "/" + String(previous.trust.device.device)
        let new = root + "/" + String(identity.device)
        if old == new { return nil }
        let next = try readPeer(new, local: local, conversation: identity.conversation, db: db, key: key)
        if let next, next.trust.device != identity { throw PrivateMessagingStateError.identityChanged }
        try write(previous, to: old, db: db, key: key, maximum: Self.maximumStateBytes)
        if next != nil { try erase(new, db: db) }
        return next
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
            let previous = try readPeer(peerRow, local: device.id, conversation: peer.trust.device.conversation,
                                        db: db, key: key)
            var selected = peer
            if let existing = try selectDirectPeer(peer.trust.device, previous: previous, local: device.id, db: db, key: key) {
                selected = existing
                selected.trust = peer.trust
                selected.catchUp = peer.catchUp
            }
            try write(selected, to: peerRow, db: db, key: key, maximum: Self.maximumStateBytes)
        }
        if let attribution = snapshot.attribution {
            guard let attributionRow else { throw PrivateMessagingStateError.writeFailed }
            try write(attribution, to: attributionRow, db: db, key: key, maximum: 2048)
        }
        if let archive = change.archive {
            let row = try archiveRow(archive.id)
            guard archive.value.valid else { throw PrivateMessagingStateError.writeFailed }
            if let previous: History = try read(row, db: db, key: key, maximum: Self.maximumArchiveBytes) {
                guard previous.body == archive.value.body, previous.envelopeDigest == archive.value.envelopeDigest,
                      previous.portable.map({ $0 == archive.value.portable }) ?? true
                else { throw PrivateMessagingStateError.identityChanged }
                if previous.portable == nil, let portable = archive.value.portable {
                    try rememberRecovery(portable, archive: archive.id, db: db, key: key)
                    try write(archive.value, to: row, db: db, key: key, maximum: Self.maximumArchiveBytes)
                }
            } else {
                if let portable = archive.value.portable {
                    try rememberRecovery(portable, archive: archive.id, db: db, key: key)
                }
                try write(archive.value, to: row, db: db, key: key, maximum: Self.maximumArchiveBytes)
            }
        }
    }

    private func rememberRecovery(_ row: PrivateMessagingRecovery.Row, archive: String, db: OpaquePointer,
                                  key: SymmetricKey) throws {
        guard row.archive == archive, row.valid(for: owner.member) else { throw PrivateMessagingRecovery.Failure.invalidSegment }
        // Locally authenticated text remains the authority when a restored
        // copy of the same archive coordinate contains different data.
        if try recoveredHistory(conversation: row.conversation, archive: archive, db: db, key: key) == row { return }
        let previous: UInt64 = try read(Self.recoverySequenceRow, db: db, key: key, maximum: 512) ?? 0
        guard previous < UInt64.max else { throw PrivateMessagingStateError.writeFailed }
        let next = previous + 1
        try write(row, to: Self.backupRow(next), db: db, key: key, maximum: Self.maximumArchiveBytes)
        try write(next, to: Self.recoverySequenceRow, db: db, key: key, maximum: 512)
    }

    private static func backupRow(_ sequence: UInt64) -> String {
        let text = String(sequence)
        return "backup/" + String(repeating: "0", count: 20 - text.utf8.count) + text
    }

    private static func recoveredRow(_ conversation: String, _ archive: String) -> String {
        "recovered/" + PrivateMessagingOwner.digest([conversation, archive])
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
        try updateWrappingKey(.init(value: key, initializing: false))
    }

    private func updateWrappingKey(_ key: WrappingKey) throws {
        let query = scope.query(service: service, account: owner.storageKey)
        let attributes = [kSecValueData as String: key.bytes]
        guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess
        else { throw PrivateMessagingStateError.writeFailed }
    }

    private func fileIsAbsent() throws -> Bool { try pathIsAbsent(file.path) }

    private func sidecarsAreAbsent() throws -> Bool {
        try ["-journal", "-wal", "-shm"].allSatisfy { try pathIsAbsent(file.path + $0) }
    }

    private func pathIsAbsent(_ path: String) throws -> Bool {
        var status = stat()
        if path.withCString({ lstat($0, &status) }) == 0 { return false }
        guard errno == ENOENT else { throw PrivateMessagingStateError.readFailed }
        return true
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

    private func erase(_ row: String, db: OpaquePointer) throws {
        let query = try statement("DELETE FROM vault WHERE row = ?1", db: db)
        defer { sqlite3_finalize(query) }
        try row.withCString { name in
            guard sqlite3_bind_text(query, 1, name, -1, nil) == SQLITE_OK, sqlite3_step(query) == SQLITE_DONE
            else { throw PrivateMessagingStateError.writeFailed }
            sqlite3_clear_bindings(query)
        }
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
