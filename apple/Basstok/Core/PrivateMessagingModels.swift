import Foundation


struct PrivateMessagingProfile: Decodable, Equatable, Sendable {
    let jid: String
    let host: String
    let port: UInt16
    let tls: String
    let omemo: String
    let sentArchive: Bool?
    let archiveInbox: Bool?
    var guardedDeviceEnrollment: Bool? = nil
    var boundDeviceCredentials: Bool? = nil
    var readableHistoryRecovery: Bool? = nil
    var encryptedRooms: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case jid, host, port, tls, omemo
        case sentArchive = "sent_archive"
        case archiveInbox = "archive_inbox"
        case guardedDeviceEnrollment = "guarded_device_enrollment"
        case boundDeviceCredentials = "bound_device_credentials"
        case readableHistoryRecovery = "readable_history_recovery"
        case encryptedRooms = "encrypted_rooms"
    }

    var valid: Bool {
        Self.validJID(jid, domain: host) && Self.validHostname(host) && port > 0 &&
            tls == "direct" && omemo == "eu.siacs.conversations.axolotl" &&
            (boundDeviceCredentials != true || guardedDeviceEnrollment == true) &&
            (encryptedRooms != true || (sentArchive == true && archiveInbox == true && boundDeviceCredentials == true))
    }

    var supportsFirstParty: Bool {
        guard valid, sentArchive == true else { return false }
        if guardedDeviceEnrollment == true { return true }
        return false
    }

    var supportsBoundCredentials: Bool {
        supportsFirstParty && guardedDeviceEnrollment == true && boundDeviceCredentials == true
    }

    var supportsReadableHistoryRecovery: Bool {
        supportsBoundCredentials && readableHistoryRecovery == true
    }

    var supportsEncryptedRooms: Bool {
        supportsBoundCredentials && encryptedRooms == true
    }

    static func validJID(_ value: String, domain: String? = nil) -> Bool {
        guard value.utf8.count <= 318 else { return false }
        let components = value.split(separator: "@", omittingEmptySubsequences: false)
        guard components.count == 2, PrivateMessagingCredential.validHex(String(components[0])) else { return false }
        let host = String(components[1])
        return (domain == nil || domain == host) && validHostname(host)
    }

    fileprivate static func validHostname(_ value: String) -> Bool {
        let dns = value.utf8
        guard !dns.isEmpty, dns.count <= 253 else { return false }
        let ascii = { (byte: UInt8) in (48...57).contains(byte) || (97...122).contains(byte) }
        return dns.split(separator: 46, omittingEmptySubsequences: false).allSatisfy { label in
            guard let first = label.first, let last = label.last else { return false }
            return label.count <= 63 && ascii(first) && ascii(last) && label.allSatisfy { ascii($0) || $0 == 45 }
        }
    }
}

struct PrivateMessagingInboxPage: Decodable, Sendable {
    let owner: MemberIdentity
    let items: [MessagesRootEntry]
    let encryptedDirect: [PrivateMessagingInboxRow]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case owner, items
        case encryptedDirect = "encrypted_direct"
        case nextCursor = "next_cursor"
    }
}

struct PrivateMessagingInboxRow: Decodable, Hashable, Identifiable, Sendable {
    struct Peer: Decodable, Hashable, Sendable {
        let jid: String
        let identity: MemberIdentity
        let displayName: String?

        enum CodingKeys: String, CodingKey {
            case jid, identity
            case displayName = "display_name"
        }
    }

    let conversationID: String
    let peer: Peer
    let visibleThrough: String
    var id: String { conversationID }

    enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case peer
        case visibleThrough = "visible_through"
    }

    func isValid(owner: MemberIdentity, profile: PrivateMessagingProfile) -> Bool {
        guard PrivateMessagingCredential.validHex(conversationID), peer.identity.accountID != owner.accountID,
              ActivityPush.validReference(peer.identity.accountID), ActivityPush.validReference(peer.identity.memberID),
              peer.jid != profile.jid, PrivateMessagingProfile.validJID(peer.jid, domain: profile.host),
              peer.displayName.map({ !$0.isEmpty && $0.utf8.count <= 256 &&
                  !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) ?? true,
              visibleThrough.utf8.count <= 20, let sequence = UInt64(visibleThrough)
        else { return false }
        return sequence > 0 && String(sequence) == visibleThrough
    }
}


struct PrivateMessagingRoomLocator: Hashable, Sendable {
    let accountID: String
    let roomID: String

    var valid: Bool {
        (1...128).contains(accountID.utf8.count) && accountID.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45
        } && Self.validID(roomID)
    }

    var apiPath: String { "api/v1/xmpp/rooms/\(accountID)/\(roomID)" }
    var joinPath: String { "/xmpp/rooms/\(accountID)/\(roomID)" }
    func jid(host: String) -> String { "room-\(accountID).\(roomID)@\(host)" }

    func admitsJID(_ value: String, host: String) -> Bool {
        if value == jid(host: host) { return true }
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == host,
              (5...64).contains(parts[0].utf8.count), !PrivateMessagingCredential.validHex(String(parts[0]))
        else { return false }
        let local = parts[0].utf8
        let ascii = { (byte: UInt8) in (48...57).contains(byte) || (97...122).contains(byte) }
        guard let first = local.first, let last = local.last else { return false }
        return ascii(first) && ascii(last) && local.allSatisfy { ascii($0) || $0 == 45 }
    }

    static func validID(_ value: String) -> Bool {
        value.utf8.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    func validJoinURL(_ url: URL) -> Bool {
        guard url.absoluteString.utf8.count <= 2048,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", let host = parts.host,
              PrivateMessagingProfile.validHostname(host), parts.user == nil, parts.password == nil,
              parts.percentEncodedPath == joinPath, parts.percentEncodedQuery == nil, parts.fragment == nil
        else { return false }
        return parts.port.map { (1...65535).contains($0) } ?? true
    }
}

struct PrivateMessagingRoom: Decodable, Equatable, Identifiable, Sendable {
    static let maximumMembers = 32

    struct Participant: Decodable, Equatable, Sendable {
        let member: MemberIdentity
        let jid: String
    }

    struct Invitation: Decodable, Equatable, Sendable {
        let member: MemberIdentity
        let invitationID: String
        let joinURL: URL

        enum CodingKeys: String, CodingKey {
            case member
            case invitationID = "invitation_id"
            case joinURL = "join_url"
        }
    }

    private let roomID: String
    private let accountID: String
    let title: String
    let founder: MemberIdentity
    let membershipRevision: String
    let members: [MemberIdentity]
    let invited: Bool
    let jid: String?
    let joinURL: URL
    let invitationID: String?
    let memberJIDs: [Participant]?
    let invitations: [Invitation]?

    var id: PrivateMessagingRoomLocator { .init(accountID: accountID, roomID: roomID) }

    enum CodingKeys: String, CodingKey {
        case roomID = "id"
        case accountID = "room_account_id"
        case title, founder, members, invited, jid, invitations
        case membershipRevision = "membership_revision"
        case joinURL = "join_url"
        case invitationID = "invitation_id"
        case memberJIDs = "member_jids"
    }

    static func validTitle(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
    }

    func valid(owner: MemberIdentity, profile: PrivateMessagingProfile,
               expected: PrivateMessagingRoomLocator? = nil) -> Bool {
        let bindings = memberJIDs ?? []
        let pending = invitations ?? []
        let selected = Set(members)
        guard profile.supportsEncryptedRooms, id.valid, expected == nil || expected == id,
              founder.accountID == id.accountID, Self.validTitle(title), id.validJoinURL(joinURL),
              let revision = PrivateMessagingRecovery.decimal(membershipRevision),
              selected.count == members.count, members.count + pending.count <= Self.maximumMembers,
              pending.isEmpty || founder == owner, Set(pending.map(\.member)).count == pending.count,
              Set(pending.map(\.invitationID)).count == pending.count,
              pending.allSatisfy({ !selected.contains($0.member) &&
                  PrivateMessagingRoomLocator.validID($0.invitationID) && id.validJoinURL($0.joinURL) })
        else { return false }
        if invited {
            return owner != founder && revision == 0 && jid == nil && members.isEmpty && bindings.isEmpty &&
                pending.isEmpty && invitationID.map(PrivateMessagingRoomLocator.validID) == true
        }
        return revision > 0 && invitationID == nil && jid.map({ id.admitsJID($0, host: profile.host) }) == true &&
            selected.contains(founder) && selected.contains(owner) &&
            bindings.count == selected.count && Set(bindings.map(\.member)) == selected &&
            Set(bindings.map(\.jid)).count == bindings.count &&
            bindings.allSatisfy { PrivateMessagingProfile.validJID($0.jid, domain: profile.host) } &&
            bindings.first(where: { $0.member == owner })?.jid == profile.jid
    }
}

struct PrivateMessagingRoomsPage: Decodable, Sendable {
    let items: [PrivateMessagingRoom]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

struct PrivateMessagingRoomSentReceipt: Decodable, Sendable {
    let archiveID: String
    let originID: String
    let membershipRevision: String
    let recordedAtMS: String
    let devicesSHA256: String?
    let content: PrivateMessagingEnvelope

    enum CodingKeys: String, CodingKey {
        case archiveID = "archive_id"
        case originID = "origin_id"
        case membershipRevision = "membership_revision"
        case recordedAtMS = "recorded_at_ms"
        case devicesSHA256 = "devices_sha256"
        case content
    }

    func matches(origin: String, revision: String, devicesSHA256: String, expected: PrivateMessagingEnvelope) -> Bool {
        PrivateMessagingCredential.validHex(archiveID) && originID == origin && membershipRevision == revision &&
            PrivateMessagingRecovery.decimal(recordedAtMS).map { (1...PrivateMessagingRecovery.maximumTimestamp).contains($0) } == true &&
            PrivateMessagingCredential.validHex(devicesSHA256) && self.devicesSHA256 == devicesSHA256 &&
            content.validForRoom && content == expected
    }
}

struct PrivateMessagingRecipient: Decodable, Equatable, Sendable {
    let jid: String
    let identity: MemberIdentity
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case jid, identity
        case displayName = "display_name"
    }

    var valid: Bool {
        PrivateMessagingProfile.validJID(jid) && ActivityPush.validReference(identity.accountID) &&
            ActivityPush.validReference(identity.memberID) && displayName.utf8.count <= 256 &&
            !displayName.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

struct PrivateMessagingCredentials: Decodable, Sendable {
    enum DisplacedCredentialStatus: Equatable, Sendable { case unconfirmed, present, absent }

    struct Item: Decodable, Sendable {
        let id: String
        let activeInstallation: PrivateMessagingInstallationIdentity?

        enum CodingKeys: String, CodingKey {
            case id
            case activeInstallation = "active_installation"
        }
    }
    let items: [Item]

    var selected: Item? { items.first { $0.activeInstallation != nil } }
    var ids: Set<String> { Set(items.map(\.id)) }

    var valid: Bool {
        items.count <= PrivateMessagingCredential.maximumActive && ids.count == items.count &&
            items.allSatisfy { PrivateMessagingCredential.validHex($0.id) && ($0.activeInstallation?.valid ?? true) } &&
            items.filter { $0.activeInstallation != nil }.count <= 1
    }

    func displacedCredentialStatus(_ displaced: String, successor: String,
                                   installation: PrivateMessagingInstallationIdentity) -> DisplacedCredentialStatus {
        guard displaced != successor, selected?.id == successor, selected?.activeInstallation == installation
        else { return .unconfirmed }
        return ids.contains(displaced) ? .present : .absent
    }
}

struct PrivateMessagingInstallationIdentity: Codable, Equatable, Sendable {
    let id: UInt32
    let key: Data

    enum CodingKeys: String, CodingKey {
        case id = "device"
        case key = "identity_key"
    }

    init(id: UInt32, key: Data) {
        self.id = id
        self.key = key
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UInt32.self, forKey: .id)
        let base64 = try values.decode(String.self, forKey: .key)
        guard let key = PrivateMessagingEnvelope.base64(base64, count: 33...33),
              id > 0, PrivateMessagingBundle.keyShape(key)
        else { throw BasstokTransportError.invalidResponse }
        self.key = key
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(key.base64EncodedString(), forKey: .key)
    }

    var valid: Bool { id > 0 && PrivateMessagingBundle.keyShape(key) }
}

struct PrivateMessagingInstallationProposal: Codable, Equatable, Sendable {
    let device: PrivateMessagingInstallationIdentity
    let previous: PrivateMessagingInstallationIdentity?

    var valid: Bool {
        device.valid && (previous.map {
            $0.valid && ($0 == device || ($0.id != device.id && $0.key != device.key))
        } ?? true)
    }
}

struct PrivateMessagingCredential: Codable, Sendable {
    static let maximumActive = 8

    let id: String
    let password: String

    var valid: Bool { Self.validHex(id) && Self.validHex(password) }

    static func validHex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct PrivateMessagingNoContent: Decodable {}

struct PrivateMessagingEnvelope: Codable, Equatable, Sendable {
    static let maximumDevicesPerOwner = 8
    static let maximumRoomDevices = 256
    static let maximumBodyBytes = 64 * 1024

    struct Key: Codable, Equatable, Sendable {
        let device: UInt32
        let prekey: Bool
        let ciphertext: String
    }
    let senderDevice: UInt32
    let initializationVector: String
    let keys: [Key]
    let ciphertext: String?

    enum CodingKeys: String, CodingKey {
        case senderDevice = "sender_device"
        case initializationVector = "initialization_vector"
        case keys, ciphertext
    }

    var valid: Bool {
        valid(maximumKeys: 2 * Self.maximumDevicesPerOwner)
    }

    var validForRoom: Bool {
        guard let ciphertext, keys.allSatisfy({ $0.device != senderDevice }),
              keys.reduce(initializationVector.utf8.count + ciphertext.utf8.count,
                { $0 + $1.ciphertext.utf8.count }) <= 128 * 1024
        else { return false }
        return valid(maximumKeys: Self.maximumRoomDevices)
    }

    private func valid(maximumKeys: Int) -> Bool {
        guard senderDevice > 0, (1...maximumKeys).contains(keys.count),
              keys.allSatisfy({ $0.device > 0 && Self.base64($0.ciphertext, count: 1...2048) != nil }),
              Set(keys.map(\.device)).count == keys.count,
              let iv = Self.base64(initializationVector, count: 12...16), iv.count == 12 || iv.count == 16
        else { return false }
        return ciphertext.map { Self.base64($0, count: 1...Self.maximumBodyBytes) != nil } ?? true
    }

    static func base64(_ value: String, count: ClosedRange<Int>) -> Data? {
        guard value.utf8.count <= ((count.upperBound + 2) / 3) * 4,
              let bytes = Data(base64Encoded: value), count.contains(bytes.count), bytes.base64EncodedString() == value
        else { return nil }
        return bytes
    }

    static func validClientOrigin(_ origin: String) -> Bool {
        if let id = UUID(uuidString: origin), id.uuidString.lowercased() == origin { return true }
        let heartbeat = "omemo-heartbeat-"
        return origin.hasPrefix(heartbeat) && PrivateMessagingCredential.validHex(String(origin.dropFirst(heartbeat.count)))
    }
}

struct PrivateMessagingSentReceipt: Decodable, Sendable {
    let archiveID: String
    let originID: String
    let to: String
    let content: PrivateMessagingEnvelope
    var recordedAtMS: String? = nil

    enum CodingKeys: String, CodingKey {
        case archiveID = "archive_id"
        case originID = "origin_id"
        case to, content
        case recordedAtMS = "recorded_at_ms"
    }
}
