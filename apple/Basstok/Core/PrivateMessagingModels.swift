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

    enum CodingKeys: String, CodingKey {
        case jid, host, port, tls, omemo
        case sentArchive = "sent_archive"
        case archiveInbox = "archive_inbox"
        case guardedDeviceEnrollment = "guarded_device_enrollment"
    }

    var valid: Bool {
        Self.validJID(jid, domain: host) && Self.validHostname(host) && port > 0 &&
            tls == "direct" && omemo == "eu.siacs.conversations.axolotl"
    }

    var supportsFirstParty: Bool {
        guard valid, sentArchive == true else { return false }
        if guardedDeviceEnrollment == true { return true }
        return false
    }

    static func validJID(_ value: String, domain: String? = nil) -> Bool {
        guard value.utf8.count <= 318 else { return false }
        let components = value.split(separator: "@", omittingEmptySubsequences: false)
        guard components.count == 2, PrivateMessagingCredential.validHex(String(components[0])) else { return false }
        let host = String(components[1])
        return (domain == nil || domain == host) && validHostname(host)
    }

    private static func validHostname(_ value: String) -> Bool {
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
    struct Item: Decodable, Sendable { let id: String }
    let items: [Item]
}

struct PrivateMessagingCredential: Codable, Sendable {
    static let maximumActive = 8

    let id: String
    let password: String

    static func validHex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct PrivateMessagingNoContent: Decodable {}

struct PrivateMessagingEnvelope: Codable, Equatable, Sendable {
    static let maximumDevicesPerOwner = 8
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
        guard senderDevice > 0, (1...2 * Self.maximumDevicesPerOwner).contains(keys.count),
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

    enum CodingKeys: String, CodingKey {
        case archiveID = "archive_id"
        case originID = "origin_id"
        case to, content
    }
}
