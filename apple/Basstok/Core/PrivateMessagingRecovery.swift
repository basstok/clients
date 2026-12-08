import CryptoKit
import Foundation
import Security


enum PrivateMessagingRecovery {
    // The limit applies to nonce, ciphertext and tag together.
    // A maximum valid message plus its qualified sender, IDs and AES-GCM
    // framing uses 66,066 bytes. The request and cold-read limit is 66 KiB.
    static let maximumSealedBytes = 66 * 1024
    static let maximumPlaintextBytes = maximumSealedBytes - 28
    static let maximumRequestBytes = 4 * ((maximumSealedBytes + 2) / 3) + 1024
    static let maximumResponseBytes = 96 * 1024
    // Three 67-byte identifiers, a 10-byte direction, and four 3-byte fields.
    static let maximumRows = (maximumPlaintextBytes - 3) / 223
    static let maximumTimestamp: UInt64 = 253402300799999

    enum Failure: Error, Equatable, Sendable {
        case unavailable, invalidKey, invalidSegment, conflictingHistory, selectionChanged
    }

    enum Direction: String, Codable, Sendable {
        case incoming, outgoing
    }

    struct Row: Codable, Equatable, Sendable {
        let conversation: String
        let archive: String
        let direction: Direction
        let sender: MemberIdentity
        let stamp: UInt64
        let envelopeDigest: String
        let body: String

        func valid(for owner: MemberIdentity) -> Bool {
            PrivateMessagingCredential.validHex(conversation) && PrivateMessagingCredential.validHex(archive) &&
                sender.accountID.utf8.count <= 128 && sender.memberID.utf8.count <= 128 &&
                ActivityPush.validReference(sender.accountID) && ActivityPush.validReference(sender.memberID) &&
                (direction == .outgoing ? sender == owner : sender.accountID != owner.accountID) &&
                (1...PrivateMessagingRecovery.maximumTimestamp).contains(stamp) &&
                PrivateMessagingCredential.validHex(envelopeDigest) &&
                (1...PrivateMessagingEnvelope.maximumBodyBytes).contains(body.utf8.count)
        }

        func fields() -> [String] {
            [conversation, archive, direction.rawValue, sender.accountID, sender.memberID,
             String(stamp), envelopeDigest, body]
        }
    }

    struct Slot: Codable, Equatable, Sendable {
        let epoch: String
        let keyID: String
        let ordinal: String
        let previous: String?
        let requestID: String

        var valid: Bool {
            guard PrivateMessagingRecovery.nonceID(epoch), PrivateMessagingRecovery.nonceID(keyID),
                  PrivateMessagingRecovery.nonceID(requestID), let order = PrivateMessagingRecovery.decimal(ordinal),
                  order > 0 else { return false }
            if order == 1 { return previous == nil }
            return previous.map(PrivateMessagingCredential.validHex) == true
        }

        func associatedData(owner: PrivateMessagingOwner) -> Data {
            PrivateMessagingRecovery.fields(
                [owner.member.accountID, owner.member.memberID, owner.jid, epoch, keyID, ordinal,
                 previous ?? "", requestID],
                domain: "Basstok known history recovery v1")
        }
    }

    struct Head: Decodable, Equatable, Sendable {
        let revision: String
        let epoch: String?
        let keyID: String?
        let head: String?
        let ordinal: String?
        let cursor: String?
        var pendingRequestID: String? = nil
        var retirementPending: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case revision, epoch, head, ordinal, cursor
            case keyID = "key_id"
            case pendingRequestID = "pending_request_id"
            case retirementPending = "retirement_pending"
        }

        var valid: Bool {
            guard let current = PrivateMessagingRecovery.decimal(revision),
                  pendingRequestID.map(PrivateMessagingRecovery.nonceID) ?? true else { return false }
            if let head {
                guard let epoch, let keyID, let ordinal, let cursor,
                      PrivateMessagingRecovery.nonceID(epoch), PrivateMessagingRecovery.nonceID(keyID),
                      let order = PrivateMessagingRecovery.decimal(ordinal), order > 0, current > 0,
                      PrivateMessagingCredential.validHex(head), PrivateMessagingRecovery.validCursor(cursor)
                else { return false }
                return true
            }
            return epoch == nil && keyID == nil && ordinal == nil && cursor == nil
        }

        func sameSelection(as current: Self) -> Bool {
            revision == current.revision && epoch == current.epoch && keyID == current.keyID &&
                head == current.head && ordinal == current.ordinal && pendingRequestID == current.pendingRequestID &&
                (retirementPending == true) == (current.retirementPending == true)
        }
    }

    struct Segment: Decodable, Sendable {
        let epoch: String
        let keyID: String
        let id: String
        let ordinal: String
        let previous: String?
        let requestID: String
        let ciphertextSHA256: String
        let sealed: String
        let nextCursor: String?

        enum CodingKeys: String, CodingKey {
            case epoch, id, ordinal, previous, sealed
            case keyID = "key_id"
            case requestID = "request_id"
            case ciphertextSHA256 = "ciphertext_sha256"
            case nextCursor = "next_cursor"
        }

        var slot: Slot { .init(epoch: epoch, keyID: keyID, ordinal: ordinal, previous: previous, requestID: requestID) }

        func ciphertext() throws -> Data {
            guard slot.valid, PrivateMessagingCredential.validHex(id),
                  (nextCursor == nil) == (previous == nil),
                  nextCursor.map(PrivateMessagingRecovery.validCursor) ?? true,
                  let bytes = PrivateMessagingEnvelope.base64(sealed, count: 28...PrivateMessagingRecovery.maximumSealedBytes),
                  PrivateMessagingRecovery.digest(bytes) == ciphertextSHA256 else { throw Failure.invalidSegment }
            return bytes
        }
    }

    struct Pending: Codable, Equatable, Sendable {
        let revision: String
        let slot: Slot
        let sealed: Data
        let through: UInt64

        var valid: Bool {
            PrivateMessagingRecovery.decimal(revision) != nil && slot.valid &&
                (28...PrivateMessagingRecovery.maximumSealedBytes).contains(sealed.count) && through > 0
        }
    }

    struct Append: Encodable, Sendable {
        let revision: String
        let epoch: String
        let keyID: String
        let requestID: String
        let previous: String?
        let sealed: String
        let installation: PrivateMessagingCredential

        init(_ pending: Pending, installation: PrivateMessagingCredential) {
            revision = pending.revision
            epoch = pending.slot.epoch
            keyID = pending.slot.keyID
            requestID = pending.slot.requestID
            previous = pending.slot.previous
            sealed = pending.sealed.base64EncodedString()
            self.installation = installation
        }

        enum CodingKeys: String, CodingKey {
            case revision, epoch, previous, sealed, installation
            case keyID = "key_id"
            case requestID = "request_id"
        }

        func requestBody() throws -> Data {
            let encoder = JSONEncoder()
            // The server admits Base64 bytes plus bounded small JSON fields.
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let body = try encoder.encode(self)
            guard body.count <= PrivateMessagingRecovery.maximumRequestBytes else { throw Failure.invalidSegment }
            return body
        }
    }

    enum Maintenance: String, Sendable {
        case clear, discard, retire
    }

    // Kept in the owner vault until a new canonical selection rules out the
    // reviewed generation. This lets a later read safely finish local cleanup.
    struct PendingClear: Codable, Equatable, Sendable {
        let revision: String
        let epoch: String
        let keyID: String
        let head: String
        let requestID: String

        init(_ selection: Head, requestID: String = randomID()) throws {
            guard let epoch = selection.epoch, let keyID = selection.keyID,
                  let head = selection.head else { throw Failure.selectionChanged }
            self.revision = selection.revision
            self.epoch = epoch
            self.keyID = keyID
            self.head = head
            self.requestID = requestID
            guard valid else { throw Failure.selectionChanged }
        }

        var valid: Bool {
            guard let value = decimal(revision), value > 0, value < UInt64.max else { return false }
            return nonceID(epoch) && nonceID(keyID) && nonceID(requestID) && PrivateMessagingCredential.validHex(head)
        }

        func sameSelection(as other: Self) -> Bool {
            revision == other.revision && epoch == other.epoch && keyID == other.keyID && head == other.head
        }

        func isCleared(at current: Head) -> Bool {
            guard let prior = decimal(revision), prior < UInt64.max else { return false }
            return current.revision == String(prior + 1) && current.head == nil && current.pendingRequestID == nil
        }

        func generationIsRetired(at current: Head) -> Bool {
            guard let prior = decimal(revision), let next = decimal(current.revision), next > prior else { return false }
            return current.head == nil || current.epoch != epoch
        }
    }

    struct MaintenanceRequest: Encodable, Sendable {
        let revision: String
        let requestID: String?
        let installation: PrivateMessagingCredential

        enum CodingKeys: String, CodingKey {
            case revision, installation
            case requestID = "request_id"
        }
    }

    struct MaintenanceReceipt: Decodable, Sendable {
        let selection: Head
        let pendingRequestID: String?
        let retirementPending: Bool

        enum CodingKeys: String, CodingKey {
            case selection
            case pendingRequestID = "pending_request_id"
            case retirementPending = "retirement_pending"
        }

        var valid: Bool {
            selection.valid && selection.pendingRequestID == pendingRequestID &&
                (selection.retirementPending == true) == retirementPending
        }
    }

    struct Keychain: Sendable {
        // This service is only for one random archive key. The owner-local
        // database wrapping key and all installation secrets stay device-only.
        private static let service = "com.basstok.app.messages-recovery-key.v1"
        let scope: AppPrivateKeychainScope
        let owner: PrivateMessagingOwner

        private func query(epoch: String, keyID: String) throws -> [String: Any] {
            guard owner.valid, nonceID(epoch), nonceID(keyID) else { throw Failure.invalidKey }
            let account = digest(fields([owner.origin.absoluteString, owner.member.accountID, owner.member.memberID,
                owner.jid, epoch, keyID], domain: "Basstok iOS archive key v1"))
            var result = scope.query(service: Self.service, account: account)
            result[kSecAttrSynchronizable as String] = true
            return result
        }

        func load(epoch: String, keyID: String) throws -> SymmetricKey? {
            var request = try query(epoch: epoch, keyID: keyID)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            switch SecItemCopyMatching(request as CFDictionary, &result) {
            case errSecItemNotFound: return nil
            case errSecSuccess:
                guard let bytes = result as? Data, bytes.count == 32 else { throw Failure.invalidKey }
                return SymmetricKey(data: bytes)
            default: throw Failure.unavailable
            }
        }

        func save(_ key: SymmetricKey, epoch: String, keyID: String) throws {
            var item = try query(epoch: epoch, keyID: keyID)
            guard key.bitCount == 256 else { throw Failure.invalidKey }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            switch SecItemAdd(item as CFDictionary, nil) {
            case errSecSuccess: return
            case errSecDuplicateItem:
                guard let current = try load(epoch: epoch, keyID: keyID),
                      keyDigest(current) == keyDigest(key) else { throw Failure.selectionChanged }
            default: throw Failure.unavailable
            }
        }

        func remove(epoch: String, keyID: String) throws {
            let request = try query(epoch: epoch, keyID: keyID)
            switch SecItemDelete(request as CFDictionary) {
            case errSecSuccess, errSecItemNotFound: return
            default: throw Failure.unavailable
            }
        }
    }

    struct BackupState: Codable, Equatable, Sendable {
        let epoch: String
        let keyID: String
        let keyDigest: String
        var publishedThrough: UInt64 = 0
        var pending: Pending?

        var valid: Bool {
            PrivateMessagingRecovery.nonceID(epoch) && PrivateMessagingRecovery.nonceID(keyID) &&
                PrivateMessagingCredential.validHex(keyDigest) &&
                (pending.map { $0.valid && $0.slot.epoch == epoch && $0.slot.keyID == keyID &&
                    $0.through > publishedThrough } ?? true)
        }
    }

    struct LocalKey: Codable, Equatable, Sendable {
        let epoch: String
        let keyID: String
        private let bytes: Data

        init(key: SymmetricKey, epoch: String, keyID: String) {
            self.epoch = epoch
            self.keyID = keyID
            bytes = key.withUnsafeBytes { Data($0) }
        }

        var valid: Bool {
            nonceID(epoch) && nonceID(keyID) && bytes.count == 32
        }

        var key: SymmetricKey { SymmetricKey(data: bytes) }
    }

    struct RestorePosition: Codable, Equatable, Sendable {
        let revision: String
        let epoch: String
        let keyID: String
        let head: String
        let keyDigest: String
        var id: String?
        var ordinal: String?
        var cursor: String?

        init(_ head: Head, keyDigest: String) throws {
            guard head.valid, let epoch = head.epoch, let keyID = head.keyID, let id = head.head
            else { throw Failure.invalidSegment }
            revision = head.revision
            self.epoch = epoch
            self.keyID = keyID
            self.head = id
            self.keyDigest = keyDigest
            self.id = id
            ordinal = head.ordinal
            cursor = head.cursor
        }

        var valid: Bool {
            guard PrivateMessagingRecovery.decimal(revision) != nil,
                  PrivateMessagingRecovery.nonceID(epoch), PrivateMessagingRecovery.nonceID(keyID),
                  PrivateMessagingCredential.validHex(head), PrivateMessagingCredential.validHex(keyDigest) else { return false }
            if id == nil { return ordinal == nil && cursor == nil }
            return id.map(PrivateMessagingCredential.validHex) == true &&
                ordinal.flatMap(PrivateMessagingRecovery.decimal).map { $0 > 0 } == true &&
                cursor.map(PrivateMessagingRecovery.validCursor) == true
        }

        func belongs(to current: Head) -> Bool {
            revision == current.revision && epoch == current.epoch && keyID == current.keyID && head == current.head
        }

        func advancing(_ segment: Segment) throws -> Self {
            guard valid, segment.epoch == epoch, segment.keyID == keyID, segment.id == id,
                  segment.ordinal == ordinal, let order = ordinal.flatMap(PrivateMessagingRecovery.decimal),
                  segment.nextCursor != cursor, segment.previous != id,
                  segment.previous != head || order == 1 else { throw Failure.invalidSegment }
            var next = self
            next.id = segment.previous
            next.ordinal = order > 1 ? String(order - 1) : nil
            next.cursor = segment.nextCursor
            guard next.valid else { throw Failure.invalidSegment }
            return next
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fields(_ values: [String], domain: String = "") -> Data {
        var bytes = Data(domain.utf8)
        for value in values {
            bytes.append(contentsOf: String(value.utf8.count).utf8)
            bytes.append(58)
            bytes.append(contentsOf: value.utf8)
        }
        return bytes
    }

    static func nonceID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func randomID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    static func decimal(_ value: String) -> UInt64? {
        guard (1...20).contains(value.utf8.count), let integer = UInt64(value), String(integer) == value
        else { return nil }
        return integer
    }

    static func validCursor(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 2048 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func key(_ text: String) throws -> SymmetricKey {
        guard let bytes = PrivateMessagingEnvelope.base64(text, count: 32...32) else { throw Failure.invalidKey }
        return SymmetricKey(data: bytes)
    }

    static func keyDigest(_ key: SymmetricKey) -> String { key.withUnsafeBytes { digest(Data($0)) } }

    static func conversation(_ first: String, _ second: String) throws -> String {
        guard first != second, PrivateMessagingProfile.validJID(first), PrivateMessagingProfile.validJID(second),
              let a = first.split(separator: "@").first, let b = second.split(separator: "@").first,
              first.split(separator: "@").last == second.split(separator: "@").last
        else { throw Failure.invalidSegment }
        return digest(fields([String(a), String(b)].sorted(), domain: "Basstok hosted XMPP conversation v1"))
    }

    static func envelopeDigest(_ envelope: PrivateMessagingEnvelope, archive: String) throws -> String {
        guard PrivateMessagingCredential.validHex(archive), envelope.valid else { throw Failure.invalidSegment }
        let keys = envelope.keys.map {
            digest(fields([String($0.device), $0.prekey ? "true" : "false", $0.ciphertext],
                          domain: "Basstok XMPP device ciphertext v1"))
        }
        return digest(fields([archive, String(envelope.senderDevice), envelope.initializationVector,
                              envelope.ciphertext ?? ""] + keys, domain: "Basstok XMPP encrypted submission v1"))
    }

    struct ArchiveEvidence: Sendable {
        let conversation: String
        let archive: String
        let direction: Direction
        let sender: MemberIdentity
        let stamp: UInt64
        let envelopeDigest: String

        func authenticates(_ row: Row) -> Bool {
            row.conversation == conversation && row.archive == archive && row.direction == direction &&
                row.sender == sender && row.stamp == stamp && row.envelopeDigest == envelopeDigest
        }

        func text(_ body: String) -> Row {
            Row(conversation: conversation, archive: archive, direction: direction, sender: sender, stamp: stamp,
                envelopeDigest: envelopeDigest, body: body)
        }
    }

    struct AuthenticatedSegment: Sendable {
        let owner: PrivateMessagingOwner
        let rows: [Row]

        fileprivate init(owner: PrivateMessagingOwner, rows: [Row]) {
            self.owner = owner
            self.rows = rows
        }
    }

    static func authenticate(_ sealed: Data, owner: PrivateMessagingOwner, slot: Slot,
                             key: SymmetricKey) throws -> AuthenticatedSegment {
        try .init(owner: owner, rows: open(sealed, owner: owner, slot: slot, key: key))
    }

    static func archiveEvidence(_ archived: PrivateMessagingWire.ArchiveRow, owner: PrivateMessagingOwner,
                                peer: PrivateMessagingRecipient) throws -> ArchiveEvidence {
        let outgoing = archived.from == owner.jid
        let milliseconds = (archived.stamp.timeIntervalSince1970 * 1000).rounded()
        guard outgoing || archived.from == peer.jid,
              milliseconds.isFinite, milliseconds >= 1, milliseconds <= Double(maximumTimestamp)
        else { throw Failure.invalidSegment }
        return try archiveEvidence(owner: owner, peer: peer, archive: archived.id, origin: archived.origin,
                                   direction: outgoing ? .outgoing : .incoming, stamp: UInt64(milliseconds),
                                   content: archived.envelope)
    }

    static func archiveEvidence(owner: PrivateMessagingOwner, peer: PrivateMessagingRecipient, archive: String,
                                origin: String, direction: Direction, stamp: UInt64,
                                content: PrivateMessagingEnvelope) throws -> ArchiveEvidence {
        guard owner.member.accountID != peer.identity.accountID, content.ciphertext != nil,
              (1...128).contains(origin.utf8.count), origin.utf8.allSatisfy({ (33...126).contains($0) }),
              (1...maximumTimestamp).contains(stamp) else { throw Failure.invalidSegment }
        let pair = try conversation(owner.jid, peer.jid)
        let sender = direction == .outgoing ? owner.member : peer.identity
        let expected = digest(fields([pair, sender.accountID, sender.memberID, origin],
                                     domain: "Basstok XMPP direct stanza v1"))
        guard expected == archive else { throw Failure.invalidSegment }
        return try .init(conversation: pair, archive: expected, direction: direction, sender: sender,
                         stamp: stamp, envelopeDigest: envelopeDigest(content, archive: expected))
    }

    static func seal(_ rows: [Row], owner: PrivateMessagingOwner, slot: Slot, key: SymmetricKey,
                     nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> Data {
        guard slot.valid, (1...maximumRows).contains(rows.count), rows.allSatisfy({ $0.valid(for: owner.member) }),
              Set(rows.map(\.archive)).count == rows.count else { throw Failure.invalidSegment }
        var plaintext = fields([String(rows.count)])
        for row in rows {
            let encoded = fields(row.fields())
            guard plaintext.count + encoded.count <= maximumPlaintextBytes else { throw Failure.invalidSegment }
            plaintext.append(encoded)
        }
        guard let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce,
                                             authenticating: slot.associatedData(owner: owner)).combined
        else { throw Failure.invalidSegment }
        return sealed
    }

    static func open(_ sealed: Data, owner: PrivateMessagingOwner, slot: Slot, key: SymmetricKey) throws -> [Row] {
        guard slot.valid, (28...maximumSealedBytes).contains(sealed.count) else { throw Failure.invalidSegment }
        let box = try AES.GCM.SealedBox(combined: sealed)
        let plaintext = try AES.GCM.open(box, using: key, authenticating: slot.associatedData(owner: owner))
        var reader = Reader(bytes: Array(plaintext))
        guard let count = decimal(try reader.field()), (1...UInt64(maximumRows)).contains(count)
        else { throw Failure.invalidSegment }
        var rows: [Row] = []
        var seen: Set<String> = []
        for _ in 0..<count {
            let conversation = try reader.field()
            let archive = try reader.field()
            guard let direction = Direction(rawValue: try reader.field()) else { throw Failure.invalidSegment }
            let sender = try MemberIdentity(accountID: reader.field(), memberID: reader.field())
            guard let stamp = decimal(try reader.field()) else { throw Failure.invalidSegment }
            let row = try Row(conversation: conversation, archive: archive, direction: direction, sender: sender,
                              stamp: stamp, envelopeDigest: reader.field(), body: reader.field())
            guard row.valid(for: owner.member), seen.insert(row.archive).inserted else { throw Failure.invalidSegment }
            rows.append(row)
        }
        guard reader.offset == plaintext.count else { throw Failure.invalidSegment }
        return rows
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func field() throws -> String {
            let start = offset
            while offset < bytes.count, (48...57).contains(bytes[offset]), offset - start < 5 {
                offset += 1
            }
            guard start < offset, offset < bytes.count, bytes[offset] == 58,
                  let length = decimal(String(decoding: bytes[start..<offset], as: UTF8.self)),
                  length <= UInt64(bytes.count - offset - 1) else { throw Failure.invalidSegment }
            offset += 1
            let end = offset + Int(length)
            guard let field = String(bytes: bytes[offset..<end], encoding: .utf8) else { throw Failure.invalidSegment }
            offset = end
            return field
        }
    }
}

extension PrivateMessagingRecovery {
    enum Progress: Equatable, Sendable { case empty, more, complete }

    struct AutomaticPreference: Codable, Equatable, Sendable {
        let enabled: Bool
        let emptyRevision: String?

        private enum CodingKeys: String, CodingKey { case enabled, emptyRevision }

        init(enabled: Bool, emptyRevision: String? = nil) {
            self.enabled = enabled
            self.emptyRevision = emptyRevision
        }

        init(from decoder: Decoder) throws {
            if let legacy = try? decoder.singleValueContainer().decode(Bool.self) {
                self.init(enabled: legacy)
                return
            }
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self.init(enabled: try fields.decode(Bool.self, forKey: .enabled),
                      emptyRevision: try fields.decodeIfPresent(String.self, forKey: .emptyRevision))
        }

        func permitsStartingBackup(at head: Head) -> Bool {
            enabled && head.head == nil && (head.revision == "0" || head.revision == emptyRevision)
        }
    }

    struct Status: Sendable {
        let selection: Head
        let automatic: Bool?
        let mayDiscard: Bool
    }

    enum Request: Sendable {
        case backup, restore(String?), revealKey, saveWithKeychain
        case enableAutomatic(Head), disableAutomatic
        case maintenance(Maintenance, Head)
    }

    enum Result: Sendable {
        case progress(Progress), key(String), selected(Head), changed
    }

    struct Operation: Sendable {
        let api: BasstokAPI
        let owner: PrivateMessagingOwner
        let state: PrivateMessagingState
        let authorize: @Sendable () async throws -> Void

        private func refreshProfile() async throws {
            try await authorize()
            guard let profile = try await api.privateMessagingProfile(), profile.jid == owner.jid,
                  profile.supportsReadableHistoryRecovery else { throw Failure.unavailable }
            try await authorize()
        }

        func inspect() async throws -> Head {
            try await refreshProfile()
            return try await api.privateMessagingRecoveryHead()
        }

        func canDiscard(_ head: Head) async throws -> Bool {
            guard let pending = head.pendingRequestID else { return false }
            return try await state.recoveryBackup()?.pending?.slot.requestID != pending
        }

        func status() async throws -> Status {
            let head = try await inspect()
            try await reconcileClear(at: head)
            let preference = try await state.automaticRecoveryPreference()
            let automatic = preference.map { value in
                head.head == nil ? value.permitsStartingBackup(at: head) : value.enabled
            }
            let mayDiscard = try await canDiscard(head)
            return .init(selection: head, automatic: automatic, mayDiscard: mayDiscard)
        }

        func enableAutomatic(expected: Head) async throws {
            let current = try await inspect()
            guard expected.sameSelection(as: current), current.retirementPending != true,
                  current.pendingRequestID == nil else { throw Failure.selectionChanged }
            try await reconcileClear(at: current)
            try await authorize()
            let clearedRevision = current.head == nil && current.revision != "0" ? current.revision : nil
            try await state.setAutomaticRecovery(true, emptyRevision: clearedRevision)
        }

        func disableAutomatic() async throws {
            try await authorize()
            try await state.setAutomaticRecovery(false)
        }

        func backupStep(key suppliedKey: SymmetricKey? = nil, login: PrivateMessagingCredential,
                        saveWithPlatform: Bool = false, automatic: Bool = false) async throws -> Progress {
            let head = try await inspect()
            try await reconcileClear(at: head)
            var saved = try await state.recoveryBackup()
            guard head.retirementPending != true,
                  head.pendingRequestID == nil || saved?.pending?.slot.requestID == head.pendingRequestID
            else { throw Failure.selectionChanged }
            if let previous = saved, let pending = previous.pending,
               head.pendingRequestID == nil, head.revision != pending.revision,
               head.epoch != previous.epoch || head.keyID != previous.keyID {
                // Discard a stage superseded or retired by another operation.
                // A failed initial stage can share the next empty revision.
                try await authorize()
                try state.recoveryKeychain.remove(epoch: previous.epoch, keyID: previous.keyID)
                try await state.discardStagedRecoveryBackup(previous)
                saved = nil
            }
            if automatic, head.head == nil, saved?.pending == nil,
               try await state.automaticRecoveryPreference()?.permitsStartingBackup(at: head) != true {
                // A newer empty selection is a deliberate clear. A manual backup may start over.
                try await authorize()
                try await state.setAutomaticRecovery(false)
                return .empty
            }
            let key = try await backupKey(suppliedKey, head: head, pending: saved?.pending)
            let keyDigest = PrivateMessagingRecovery.keyDigest(key)
            let priorGenerationWasRetired = head.head == nil && head.pendingRequestID == nil &&
                (saved?.pending == nil && (saved?.publishedThrough ?? 0) > 0)
            var backup: BackupState
            if let prior = saved, !priorGenerationWasRetired {
                guard prior.keyDigest == keyDigest else { throw Failure.invalidKey }
                backup = prior
            } else if let epoch = head.epoch, let keyID = head.keyID {
                guard let cursor = head.cursor else { throw Failure.invalidSegment }
                let segment = try await api.privateMessagingRecoverySegment(cursor: cursor)
                _ = try verifyHead(segment, head: head, key: key)
                backup = .init(epoch: epoch, keyID: keyID, keyDigest: keyDigest)
            } else {
                backup = .init(epoch: randomID(), keyID: randomID(), keyDigest: keyDigest)
            }
            if let pending = backup.pending {
                let accepted: Head
                if head.revision == pending.revision && head.head == pending.slot.previous {
                    if saveWithPlatform { try stagePlatformKey(key, backup: backup) }
                    try await authorize()
                    accepted = try await api.appendPrivateMessagingRecovery(pending, installation: login)
                } else {
                    accepted = head
                }
                return try await confirmPending(pending, when: accepted, backup: backup, key: key,
                                                saveWithPlatform: saveWithPlatform)
            }
            guard (head.epoch == nil && backup.publishedThrough == 0) ||
                    (head.epoch == backup.epoch && head.keyID == backup.keyID) else { throw Failure.selectionChanged }
            guard let batch = try await state.recoveryCandidates(after: backup.publishedThrough) else {
                if saveWithPlatform, let epoch = head.epoch, let id = head.keyID,
                   try state.recoveryKeychain.load(epoch: epoch, keyID: id) == nil {
                    try await rememberKey(key, in: state.recoveryKeychain)
                }
                return head.head == nil ? .empty : .complete
            }
            let ordinal = head.ordinal.flatMap(PrivateMessagingRecovery.decimal) ?? 0
            guard ordinal < UInt64.max else { throw Failure.invalidSegment }
            let slot = Slot(epoch: backup.epoch, keyID: backup.keyID, ordinal: String(ordinal + 1),
                            previous: head.head, requestID: randomID())
            let pending = try Pending(revision: head.revision, slot: slot,
                sealed: PrivateMessagingRecovery.seal(batch.rows, owner: owner, slot: slot, key: key), through: batch.through)
            backup.pending = pending
            try await authorize()
            let localKey = LocalKey(key: key, epoch: backup.epoch, keyID: backup.keyID)
            try await state.stageRecoveryBackup(backup, replacing: saved, securing: localKey)
            try await authorize()
            if saveWithPlatform { try stagePlatformKey(key, backup: backup) }
            try await authorize()
            let accepted = try await api.appendPrivateMessagingRecovery(pending, installation: login)
            return try await confirmPending(pending, when: accepted, backup: backup, key: key,
                                            saveWithPlatform: saveWithPlatform)
        }

        private func stagePlatformKey(_ key: SymmetricKey, backup: BackupState) throws {
            try Task.checkCancellation()
            try state.recoveryKeychain.save(key, epoch: backup.epoch, keyID: backup.keyID)
        }

        private func backupKey(_ supplied: SymmetricKey?, head: Head, pending: Pending?) async throws -> SymmetricKey {
            if let supplied { return supplied }
            if let pending {
                guard let key = try await state.savedRecoveryKey(epoch: pending.slot.epoch, keyID: pending.slot.keyID)
                else { throw Failure.invalidKey }
                return key
            }
            if let epoch = head.epoch, let keyID = head.keyID {
                guard let key = try await selectedKey(epoch: epoch, keyID: keyID)
                else { throw Failure.invalidKey }
                return key
            }
            return SymmetricKey(size: .bits256)
        }

        private func selectedKey(epoch: String, keyID: String) async throws -> SymmetricKey? {
            if let key = try await state.savedRecoveryKey(epoch: epoch, keyID: keyID) { return key }
            return try state.recoveryKeychain.load(epoch: epoch, keyID: keyID)
        }

        private func verifyHead(_ segment: Segment, head: Head, key: SymmetricKey) throws -> [Row] {
            guard segment.id == head.head, segment.ordinal == head.ordinal,
                  segment.epoch == head.epoch, segment.keyID == head.keyID else { throw Failure.selectionChanged }
            return try PrivateMessagingRecovery.open(segment.ciphertext(), owner: owner, slot: segment.slot, key: key)
        }

        private func nextSegment(_ saved: RestorePosition, startingAt head: RestorePosition) async throws
                -> (Segment, RestorePosition) {
            guard let cursor = saved.cursor else { throw Failure.selectionChanged }
            do {
                let segment = try await api.privateMessagingRecoverySegment(cursor: cursor)
                return (segment, try saved.advancing(segment))
            } catch let error as BasstokAPIError where error.status == 409 &&
                    error.code == "xmpp_recovery_conflict" && cursor != head.cursor {
                try await authorize()
                guard let fresh = head.cursor else { throw Failure.selectionChanged }
                let segment = try await api.privateMessagingRecoverySegment(cursor: fresh)
                return (segment, try head.advancing(segment))
            }
        }

        private func confirmPending(_ pending: Pending, when head: Head, backup: BackupState,
                                    key: SymmetricKey, saveWithPlatform: Bool) async throws -> Progress {
            guard head.epoch == pending.slot.epoch, head.keyID == pending.slot.keyID,
                  let target = decimal(pending.slot.ordinal), let current = head.ordinal.flatMap(decimal),
                  current >= target else { throw Failure.selectionChanged }
            let position = try RestorePosition(head, keyDigest: keyDigest(key))
            let resolution = try await state.recoveryPublicationPosition()
            let receipt = (resolution?.belongs(to: head) == true ? resolution : nil) ?? position
            guard receipt.keyDigest == position.keyDigest else { throw Failure.selectionChanged }
            try await authorize()
            let (segment, next) = try await nextSegment(receipt, startingAt: position)
            guard let ordinal = decimal(segment.ordinal), ordinal >= target else { throw Failure.selectionChanged }
            let ciphertext = try segment.ciphertext()
            if ordinal == target {
                guard segment.slot == pending.slot, ciphertext == pending.sealed else { throw Failure.selectionChanged }
                try await authorize()
                try await state.confirmRecoveryPublication(backup: backup)
                if saveWithPlatform {
                    try await authorize()
                    try state.recoveryKeychain.save(key, epoch: backup.epoch, keyID: backup.keyID)
                }
                return try await state.hasRecoveryCandidates(after: pending.through) ? .more : .complete
            } else {
                try await authorize()
                try await state.saveRecoveryPublicationPosition(next, replacing: resolution)
            }
            return .more
        }

        private func checkedKey(_ supplied: SymmetricKey?) async throws -> LocalKey {
            let head = try await inspect()
            guard let epoch = head.epoch, let id = head.keyID, let cursor = head.cursor else { throw Failure.unavailable }
            let key: SymmetricKey
            if let supplied { key = supplied }
            else if let saved = try await selectedKey(epoch: epoch, keyID: id) { key = saved }
            else { throw Failure.invalidKey }
            let segment = try await api.privateMessagingRecoverySegment(cursor: cursor)
            _ = try verifyHead(segment, head: head, key: key)
            try await authorize()
            return .init(key: key, epoch: epoch, keyID: id)
        }

        func recoveryCode() async throws -> String {
            let current = try await checkedKey(nil)
            return current.key.withUnsafeBytes { Data($0).base64EncodedString() }
        }

        func rememberKey(_ key: SymmetricKey? = nil, in keychain: Keychain) async throws {
            let current = try await checkedKey(key)
            try keychain.save(current.key, epoch: current.epoch, keyID: current.keyID)
        }

        func restoreStep() async throws -> Progress {
            let head = try await inspect()
            guard let epoch = head.epoch, let id = head.keyID else { return .empty }
            guard let key = try await selectedKey(epoch: epoch, keyID: id) else { throw Failure.invalidKey }
            return try await restoreStep(key: key, selected: head)
        }

        func restoreStep(from keychain: Keychain) async throws -> Progress {
            let head = try await inspect()
            try await reconcileClear(at: head)
            guard let epoch = head.epoch, let id = head.keyID, let key = try keychain.load(epoch: epoch, keyID: id)
            else { return .empty }
            let progress = try await restoreStep(key: key, selected: head)
            if progress == .complete {
                try await authorize()
                try await state.adoptAutomaticRecovery()
            }
            return progress
        }

        func restoreStep(key: SymmetricKey) async throws -> Progress {
            let head = try await inspect()
            return try await restoreStep(key: key, selected: head)
        }

        private func restoreStep(key: SymmetricKey, selected head: Head) async throws -> Progress {
            guard head.head != nil else { return .empty }
            let digest = keyDigest(key)
            let fresh = try RestorePosition(head, keyDigest: digest)
            let previous = try await state.recoveryPosition()
            let position: RestorePosition
            if let previous, previous.belongs(to: head) {
                guard previous.keyDigest == digest else { throw Failure.invalidKey }
                position = previous
            } else {
                position = fresh
            }
            guard position.cursor != nil else { return .complete }
            let (segment, next) = try await nextSegment(position, startingAt: fresh)
            let authenticated = try PrivateMessagingRecovery.authenticate(segment.ciphertext(), owner: owner, slot: segment.slot, key: key)
            try await authorize()
            let localKey = LocalKey(key: key, epoch: position.epoch, keyID: position.keyID)
            try await state.importRecovery(authenticated, advancing: next, from: previous, securing: localKey)
            return next.cursor == nil ? .complete : .more
        }

        func maintain(_ action: Maintenance, expected: Head, login: PrivateMessagingCredential) async throws -> Head {
            let current = try await inspect()
            guard expected.sameSelection(as: current), let revision = decimal(current.revision)
            else { throw Failure.selectionChanged }
            let request: String?
            let clear: PendingClear?
            switch action {
            case .clear:
                guard current.head != nil, current.retirementPending != true, current.pendingRequestID == nil
                else { throw Failure.selectionChanged }
                try await reconcileClear(at: current)
                try await authorize()
                let selected = try await state.stageRecoveryClear(PendingClear(current))
                clear = selected
                request = selected.requestID
            case .discard:
                guard let pending = current.pendingRequestID, try await canDiscard(current)
                else { throw Failure.selectionChanged }
                clear = nil
                request = pending
            case .retire:
                guard current.retirementPending == true else { throw Failure.selectionChanged }
                try await reconcileClear(at: current)
                clear = nil
                request = nil
            }
            try await authorize()
            let result: Head
            do {
                result = try await api.maintainPrivateMessagingRecovery(action, revision: current.revision,
                    requestID: request, installation: login)
            } catch {
                guard let clear, let readback = try? await inspect(), clear.isCleared(at: readback) else { throw error }
                result = readback
            }
            try await authorize()
            switch action {
            case .clear:
                guard clear?.isCleared(at: result) == true else { throw Failure.selectionChanged }
                try await reconcileClear(at: result)
            case .discard:
                guard let next = decimal(result.revision), next > revision,
                      result.head == current.head, result.pendingRequestID == nil
                else { throw Failure.selectionChanged }
            case .retire:
                guard result.revision == current.revision, result.head == current.head,
                      result.pendingRequestID == current.pendingRequestID else { throw Failure.selectionChanged }
            }
            return result
        }

        private func reconcileClear(at head: Head) async throws {
            guard let pending = try await state.pendingRecoveryClear(), pending.generationIsRetired(at: head) else { return }
            try await authorize()
            try state.recoveryKeychain.remove(epoch: pending.epoch, keyID: pending.keyID)
            try await state.finishRecoveryClear(pending)
        }
    }
}
