import Foundation
import Observation
import SwiftUI
import WebKit
import QuickLook


enum LinkedWebsiteAvailability {
    // The public 1.0 signer supplies this Boolean in the signed app Info.plist.
    static let enabled: Bool = {
        return Bundle.main.object(forInfoDictionaryKey: "BasstokPublicFreeRelease") as? Bool != true
    }()
}

struct LinkedWebsitePosition: Codable, Sendable {
    let url: String
    let message: WebsiteMessageIdentity
    let read_at: String
}

enum WebsiteReadMode: String, Codable, Sendable { case server, deviceDocument = "device_document" }
enum WebsiteAddIntent: String, Encodable, Sendable { case connect, additionalLogin = "additional_login" }

struct WebsiteDeviceDocument: Encodable, Sendable {
    let consent_version = "website-device-document-1"
    let url: String
    let html: String
}

struct LinkedWebsite: Codable, Identifiable, Sendable {
    let id: String
    let base_url: String
    let name: String
    let generation: String
    let created_at: String
    var read_mode: WebsiteReadMode = .server
    var source: WebsiteSource = .xenforo
    let consent_at: String?
    let consent_version: String?
    let source_name: String?
    let positions: [LinkedWebsitePosition]

    var hasSavedWebsiteSession: Bool {
        read_mode == .server && consent_at != nil && (consent_version == "website-server-browser-access-1" || source_name?.isEmpty == false &&
            ["website-server-read-1", "website-server-sign-in-1"].contains(consent_version ?? ""))
    }
    var hasVerifiedWebsiteIdentity: Bool { hasSavedWebsiteSession && source_name?.isEmpty == false }
    var signedInLabel: String { hasVerifiedWebsiteIdentity ? name + " · " + (source_name ?? "") : name }

    var preferredReaderURL: String {
        positions.sorted { $0.read_at > $1.read_at }.compactMap {
            websiteReaderAddress($0.url, baseURL: base_url)
        }.first ?? base_url
    }
}

struct WebsiteInstallation: Decodable, Sendable {
    enum State: String, Decodable, Sendable { case ready, needsInteraction = "needs_interaction" }
    let base_url: String
    let name: String
    let state: State
}

struct WebsiteBrowserAuthorization: Encodable, Sendable {
    let consent_version = "website-server-browser-access-1"
    let cookies: [WebsiteSessionCookie]
}

struct WebsiteSessionCookie: Codable, Sendable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expires_at: UInt64
    let secure: Bool
    let http_only: Bool
}


enum WebsiteSource: String, Codable, Sendable { case xenforo }
struct XenForoMemberID: Codable, Hashable, Sendable { let value: String }
struct XenForoMemberTarget: Decodable, Hashable, Sendable {
    let member: XenForoMemberID
    let url: String
}
struct XenForoMemberProfile: Decodable, Sendable {
    struct Field: Decodable, Sendable { let label: String; let value: String }
    let member: XenForoMemberID
    let name: String
    let title: String?
    let image: String?
    let fields: [Field]
}
struct XenForoThreadID: Codable, Hashable, Sendable { let value: String }
struct XenForoConversationID: Codable, Hashable, Sendable { let value: String }
struct XenForoPostID: Codable, Hashable, Sendable { let value: String }
struct XenForoAttachmentID: Codable, Hashable, Sendable { let value: String }
struct XenForoConversationMessageID: Codable, Hashable, Sendable { let value: String }
func validXenForoID(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 20 && value.first != "0" && value.utf8.allSatisfy { (48...57).contains($0) }
}
enum XenForoResource: Codable, Hashable, Sendable {
    case thread(XenForoThreadID), conversation(XenForoConversationID)
    private enum Keys: String, CodingKey { case type, value }
    var value: String { switch self { case .thread(let id): id.value; case .conversation(let id): id.value } }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let value = try fields.decode(String.self, forKey: .value)
        guard validXenForoID(value) else { throw BasstokTransportError.invalidResponse }
        switch try fields.decode(String.self, forKey: .type) {
        case "xenforo_thread": self = .thread(.init(value: value))
        case "xenforo_conversation": self = .conversation(.init(value: value))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        guard validXenForoID(value) else { throw BasstokTransportError.invalidResponse }
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(value, forKey: .value)
        switch self {
        case .thread: try fields.encode("xenforo_thread", forKey: .type)
        case .conversation: try fields.encode("xenforo_conversation", forKey: .type)
        }
    }
}
enum WebsiteMessageIdentity: Codable, Hashable, Sendable {
    case post(XenForoPostID), conversationMessage(XenForoConversationMessageID)
    private enum Keys: String, CodingKey { case type, value }
    var value: String { switch self { case .post(let id): id.value; case .conversationMessage(let id): id.value } }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let value = try fields.decode(String.self, forKey: .value)
        switch try fields.decode(String.self, forKey: .type) {
        case "xenforo_post" where value.hasPrefix("post-") && validXenForoID(String(value.dropFirst(5))): self = .post(.init(value: value))
        case "xenforo_conversation_message" where value.hasPrefix("convMessage-") && validXenForoID(String(value.dropFirst(12))): self = .conversationMessage(.init(value: value))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    func encode(to encoder: Encoder) throws {
        switch self {
        case .post where !value.hasPrefix("post-") || !validXenForoID(String(value.dropFirst(5))): throw BasstokTransportError.invalidResponse
        case .conversationMessage where !value.hasPrefix("convMessage-") || !validXenForoID(String(value.dropFirst(12))): throw BasstokTransportError.invalidResponse
        default: break
        }
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(value, forKey: .value)
        switch self {
        case .post: try fields.encode("xenforo_post", forKey: .type)
        case .conversationMessage: try fields.encode("xenforo_conversation_message", forKey: .type)
        }
    }
}
// Server-derived, transient
// source presentation only; names and author_reference never establish it.
enum XenForoSenderRelation: String, Decodable, Sendable { case unverified, viewer, other }


struct XenForoPostEditAvailability: Decodable, Sendable {
    let thread: XenForoThreadID
    let post: XenForoPostID
    let url: String
}
struct XenForoPostEditTarget: Encodable, Sendable {
    let generation: String
    let thread: XenForoThreadID
    let post: XenForoPostID
    let url: String
    let source_name: String
}
enum XenForoPostEditFailure: String, Decodable, Sendable {
    case unavailable, unsupported, stateChanged = "state_changed"
}
enum WebsitePostEditStatus: Decodable, Sendable {
    case editable(text: String, digest: String, url: String)
    case websiteOnly(String)
    case notSaved(XenForoPostEditFailure)
    case saved(XenForoPostID, url: String)
    case unconfirmed
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let state = try raw.decode(String.self, forKey: WebsiteReplyKey(stringValue: "state")!)
        func string(_ key: String) throws -> String { try raw.decode(String.self, forKey: WebsiteReplyKey(stringValue: key)!) }
        switch state {
        case "editable":
            guard keys == ["state", "text", "expected_text_sha256", "url"] else { throw BasstokTransportError.invalidResponse }
            let text = try string("text"), digest = try string("expected_text_sha256")
            guard text.utf8.count <= 16_384, !text.contains("\0"), digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw BasstokTransportError.invalidResponse }
            self = .editable(text: text, digest: digest, url: try string("url"))
        case "website_only":
            guard keys == ["state", "url"] else { throw BasstokTransportError.invalidResponse }
            self = .websiteOnly(try string("url"))
        case "not_saved":
            guard keys == ["state", "failure"] else { throw BasstokTransportError.invalidResponse }
            self = .notSaved(try raw.decode(XenForoPostEditFailure.self, forKey: WebsiteReplyKey(stringValue: "failure")!))
        case "saved":
            guard keys == ["state", "post", "url"] else { throw BasstokTransportError.invalidResponse }
            let post = try raw.decode(XenForoPostID.self, forKey: WebsiteReplyKey(stringValue: "post")!)
            guard post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))) else { throw BasstokTransportError.invalidResponse }
            self = .saved(post, url: try string("url"))
        case "unconfirmed":
            guard keys == ["state"] else { throw BasstokTransportError.invalidResponse }
            self = .unconfirmed
        default: throw BasstokTransportError.invalidResponse
        }
    }
}
struct WebsitePostEditDraft: Sendable {
    let id = UUID()
    let target: XenForoPostEditTarget
    var websiteURL: String
    var original = ""
    var text = ""
    var digest = ""
    var editTooLong = false
    var phase: Phase = .loading
    enum Phase: Equatable, Sendable {
        case loading, editing, saving, websiteOnly, notSaved(XenForoPostEditFailure), unconfirmed, saved(String)
    }
}

struct WebsiteReaderMessage: Decodable, Identifiable, Sendable {
    let source: WebsiteMessageIdentity
    let author_name: String
    let author_reference: String?
    let body: String
    let created_at: String?
    let reactions: String?
    let post_reaction: XenForoPostReactionAvailability?
    let links: [WebsiteReaderReference]
    let sender: XenForoSenderRelation
    let attachments: [WebsiteAttachment]
    let avatar: String?
    let author_member: XenForoMemberTarget?
    let report: XenForoPostReportTarget?
    let post_edit: XenForoPostEditAvailability?
    var id: String { source.value }
    private enum Keys: String, CodingKey { case source, author_name, author_reference, body, created_at, reactions, links, sender, attachments, avatar, author_member, post_reaction, report, post_edit }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let required: Set<String> = ["source", "author_name", "body", "links", "sender", "attachments"]
        let keys = Set(raw.allKeys.map(\.stringValue))
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(["author_reference", "created_at", "reactions", "avatar", "author_member", "post_reaction", "report", "post_edit"]))
        else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        source = try fields.decode(WebsiteMessageIdentity.self, forKey: .source)
        author_name = try fields.decode(String.self, forKey: .author_name)
        author_reference = try fields.decodeIfPresent(String.self, forKey: .author_reference)
        body = try fields.decode(String.self, forKey: .body)
        created_at = try fields.decodeIfPresent(String.self, forKey: .created_at)
        reactions = try fields.decodeIfPresent(String.self, forKey: .reactions)
        post_reaction = try fields.decodeIfPresent(XenForoPostReactionAvailability.self, forKey: .post_reaction)
        links = try fields.decode([WebsiteReaderReference].self, forKey: .links)
        sender = try fields.decode(XenForoSenderRelation.self, forKey: .sender)
        attachments = try fields.decode([WebsiteAttachment].self, forKey: .attachments)
        avatar = try fields.decodeIfPresent(String.self, forKey: .avatar)
        author_member = try fields.decodeIfPresent(XenForoMemberTarget.self, forKey: .author_member)
        report = try fields.decodeIfPresent(XenForoPostReportTarget.self, forKey: .report)
        if let report {
            guard source == .post(report.post), validXenForoID(report.thread.value),
                  report.url.utf8.count <= 4096 else { throw BasstokTransportError.invalidResponse }
        }
        post_edit = try fields.decodeIfPresent(XenForoPostEditAvailability.self, forKey: .post_edit)
        if let author_member {
            guard validXenForoID(author_member.member.value), author_reference == author_member.member.value,
                  author_member.url.utf8.count <= 4096 else { throw BasstokTransportError.invalidResponse }
        }
        if case .post = source, sender != .unverified { throw BasstokTransportError.invalidResponse }
        if case .conversationMessage = source, post_reaction != nil { throw BasstokTransportError.invalidResponse }
    }
}

struct WebsiteReaderReference: Decodable, Sendable {
    let url: String
    let label: String
    var resource: XenForoResource?
    var presentation: XenForoEntryPresentation?
    let post: XenForoPostID?
    let alert: XenForoAlertID?
    let excerpt: String?
    let unread: Bool?
    private enum Keys: String, CodingKey { case url, label, resource, presentation, post, alert, excerpt, unread }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: ["url", "label", "resource", "presentation", "post", "alert", "excerpt", "unread"]) else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        url = try fields.decode(String.self, forKey: .url); label = try fields.decode(String.self, forKey: .label)
        resource = try fields.decodeIfPresent(XenForoResource.self, forKey: .resource)
        presentation = try fields.decodeIfPresent(XenForoEntryPresentation.self, forKey: .presentation)
        post = try fields.decodeIfPresent(XenForoPostID.self, forKey: .post)
        alert = try fields.decodeIfPresent(XenForoAlertID.self, forKey: .alert)
        excerpt = try fields.decodeIfPresent(String.self, forKey: .excerpt)
        unread = try fields.decodeIfPresent(Bool.self, forKey: .unread)
        let postResource: Bool = if case .conversation? = resource { false } else { true }
        guard validWebsitePresentationText(excerpt, maximum: 512), alert.map({ validXenForoID($0.value) }) ?? true,
              unread == nil || alert != nil,
              post == nil || (presentation == nil && postResource)
        else { throw BasstokTransportError.invalidResponse }
        if let post {
            guard post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))) else { throw BasstokTransportError.invalidResponse }
        }
        if let presentation {
            switch (presentation, resource) {
            case (.forum, nil), (.thread, .thread?), (.conversation, .conversation?): break
            default: throw BasstokTransportError.invalidResponse
            }
        }
    }
}

struct XenForoAlertID: Decodable, Sendable, Hashable { let value: String }
struct XenForoSearch: Decodable, Sendable { let url: String }
struct XenForoAlertIndex: Decodable, Sendable { let url: String }

func validWebsitePresentationText(_ text: String?, maximum: Int) -> Bool {
    guard let text else { return true }
    // Source text may contain Unicode formatting (Cf), including observed
    // U+200B line-break opportunities and meaningful ZWNJ/ZWJ. Foundation's
    // controlCharacters includes Cf and would reject the entire preview batch.
    // Keep actual controls (Cc), empty text and byte bounds rejected.
    return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= maximum &&
        !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
}
struct XenForoStatistic: Decodable, Sendable {
    let label: String
    let value: String
    private enum Keys: String, CodingKey { case label, value }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["label", "value"] else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        label = try fields.decode(String.self, forKey: .label)
        value = try fields.decode(String.self, forKey: .value)
        guard validWebsitePresentationText(label, maximum: 80), validWebsitePresentationText(value, maximum: 80)
        else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoForumPresentation: Decodable, Sendable {
    let description: String?
    let image: String?
    let last_topic: String?
    let last_author: String?
    let statistics: [XenForoStatistic]?
}
struct XenForoThreadPresentation: Decodable, Sendable {
    let author: String?
    let author_reference: String?
    let last_author: String?
    let created_at: String?
    let updated_at: String?
    var preview: String?
    let image: String?
    let has_preview: Bool?
}
struct XenForoConversationParticipant: Decodable, Equatable, Sendable {
    let name: String
    let profile: XenForoMemberTarget?
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(fields.allKeys.map(\.stringValue)).isSubset(of: ["name", "profile"]) else { throw BasstokTransportError.invalidResponse }
        name = try fields.decode(String.self, forKey: WebsiteReplyKey(stringValue: "name")!)
        profile = try fields.decodeIfPresent(XenForoMemberTarget.self, forKey: WebsiteReplyKey(stringValue: "profile")!)
        guard validWebsitePresentationText(name, maximum: 256),
              profile.map({ validXenForoID($0.member.value) && $0.url.utf8.count <= 4096 }) ?? true
        else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoConversationPresentation: Decodable, Equatable, Sendable {
    let participants: [XenForoConversationParticipant]
    let last_author: String?
    let created_at: String?
    let updated_at: String?
    let preview: String?
    let image: String?
    let latest_url: String?
    let latest_message: XenForoConversationMessageID?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(values.allKeys.map(\.stringValue)).isSubset(of: ["participants", "type", "last_author", "created_at", "updated_at", "preview", "image", "latest_url", "latest_message"])
        else { throw BasstokTransportError.invalidResponse }
        func key(_ name: String) -> WebsiteReplyKey { WebsiteReplyKey(stringValue: name)! }
        participants = try values.decode([XenForoConversationParticipant].self, forKey: key("participants"))
        last_author = try values.decodeIfPresent(String.self, forKey: key("last_author"))
        created_at = try values.decodeIfPresent(String.self, forKey: key("created_at"))
        updated_at = try values.decodeIfPresent(String.self, forKey: key("updated_at"))
        preview = try values.decodeIfPresent(String.self, forKey: key("preview"))
        image = try values.decodeIfPresent(String.self, forKey: key("image"))
        latest_url = try values.decodeIfPresent(String.self, forKey: key("latest_url"))
        latest_message = try values.decodeIfPresent(XenForoConversationMessageID.self, forKey: key("latest_message"))
        let type = try values.decodeIfPresent(String.self, forKey: key("type"))
        guard type == nil || type == "xenforo_conversation", participants.count <= 16,
              validWebsitePresentationText(last_author, maximum: 256), validWebsitePresentationText(preview, maximum: 512),
              updated_at == nil || updated_at?.basstokDate != nil, created_at == nil || created_at?.basstokDate != nil,
              (image?.utf8.count ?? 0) <= 4096, (latest_url?.utf8.count ?? 0) <= 4096
        else { throw BasstokTransportError.invalidResponse }
        if let child = latest_message {
            guard latest_url != nil, child.value.hasPrefix("convMessage-"), validXenForoID(String(child.value.dropFirst(12)))
            else { throw BasstokTransportError.invalidResponse }
        }
    }
}
enum XenForoEntryPresentation: Decodable, Sendable {
    case forum(XenForoForumPresentation)
    case thread(XenForoThreadPresentation)
    case conversation(XenForoConversationPresentation)
    private enum Keys: String, CodingKey { case type }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "xenforo_forum":
            guard keys.isSubset(of: ["type", "description", "image", "last_topic", "last_author", "statistics"]) else { throw BasstokTransportError.invalidResponse }
            let value = try XenForoForumPresentation(from: decoder)
            guard validWebsitePresentationText(value.description, maximum: 1024),
                  validWebsitePresentationText(value.last_topic, maximum: 256), validWebsitePresentationText(value.last_author, maximum: 256),
                  (value.statistics?.count ?? 0) <= 8 else { throw BasstokTransportError.invalidResponse }
            self = .forum(value)
        case "xenforo_thread":
            guard keys.isSubset(of: ["type", "author", "author_reference", "last_author", "created_at", "updated_at", "preview", "image", "has_preview"]) else { throw BasstokTransportError.invalidResponse }
            let value = try XenForoThreadPresentation(from: decoder)
            guard validWebsitePresentationText(value.author, maximum: 256),
                  value.author_reference == nil || value.author != nil && validXenForoID(value.author_reference!),
                  validWebsitePresentationText(value.last_author, maximum: 256),
                  validWebsitePresentationText(value.preview, maximum: 512), value.updated_at == nil || value.updated_at?.basstokDate != nil,
                  value.created_at == nil || value.created_at?.basstokDate != nil
            else { throw BasstokTransportError.invalidResponse }
            self = .thread(value)
        case "xenforo_conversation":
            guard keys.isSubset(of: ["type", "participants", "last_author", "created_at", "updated_at", "preview", "image", "latest_url", "latest_message"]) else { throw BasstokTransportError.invalidResponse }
            let value = try XenForoConversationPresentation(from: decoder)
            self = .conversation(value)
        default: throw BasstokTransportError.invalidResponse
        }
        guard (image?.utf8.count ?? 0) <= 4096 else { throw BasstokTransportError.invalidResponse }
    }
    var image: String? { switch self { case .forum(let value): value.image; case .thread(let value): value.image; case .conversation(let value): value.image } }
    var author: String? {
        switch self {
        case .forum: nil
        case .thread(let value): value.author ?? value.last_author
        case .conversation(let value): value.participants.isEmpty ? value.last_author : value.participants.prefix(3).map(\.name).joined(separator: ", ")
        }
    }
    var authorReference: String? { if case .thread(let value) = self { value.author_reference } else { nil } }
    var preview: String? { switch self { case .forum(let value): value.description; case .thread(let value): value.preview; case .conversation(let value): value.preview } }
    var date: Date? { switch self { case .forum: nil; case .thread(let value): (value.updated_at ?? value.created_at)?.basstokDate; case .conversation(let value): (value.updated_at ?? value.created_at)?.basstokDate } }
    var isForum: Bool { if case .forum = self { true } else { false } }
}

struct XenForoThreadReplyAvailability: Decodable, Sendable {
    let thread: XenForoThreadID
    let quotable_posts: [XenForoPostID]
    var attachment_upload: XenForoAttachmentUploadAvailability? = nil
}
struct XenForoConversationReplyAvailability: Decodable, Sendable {
    let conversation: XenForoConversationID
    let quotable_messages: [XenForoConversationMessageID]
    var attachment_upload: XenForoAttachmentUploadAvailability? = nil
}
enum XenForoReplyAvailability: Decodable, Sendable {
    case thread(XenForoThreadReplyAvailability)
    case conversation(XenForoConversationReplyAvailability)

    private enum Keys: String, CodingKey { case type }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let fields = try decoder.container(keyedBy: Keys.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        switch try fields.decode(String.self, forKey: .type) {
        case "xenforo_thread_reply" where keys.subtracting(["attachment_upload"]) == ["type", "thread", "quotable_posts"]:
            let parent = try raw.nestedContainer(keyedBy: WebsiteReplyKey.self, forKey: WebsiteReplyKey(stringValue: "thread")!)
            guard Set(parent.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            var quotes = try raw.nestedUnkeyedContainer(forKey: WebsiteReplyKey(stringValue: "quotable_posts")!)
            guard let count = quotes.count, count <= 100 else { throw BasstokTransportError.invalidResponse }
            while !quotes.isAtEnd {
                let child = try quotes.nestedContainer(keyedBy: WebsiteReplyKey.self)
                guard Set(child.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            }
            self = .thread(try XenForoThreadReplyAvailability(from: decoder))
        case "xenforo_conversation_reply" where keys.subtracting(["attachment_upload"]) == ["type", "conversation", "quotable_messages"]:
            let parent = try raw.nestedContainer(keyedBy: WebsiteReplyKey.self, forKey: WebsiteReplyKey(stringValue: "conversation")!)
            guard Set(parent.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            var quotes = try raw.nestedUnkeyedContainer(forKey: WebsiteReplyKey(stringValue: "quotable_messages")!)
            guard let count = quotes.count, count <= 100 else { throw BasstokTransportError.invalidResponse }
            while !quotes.isAtEnd {
                let child = try quotes.nestedContainer(keyedBy: WebsiteReplyKey.self)
                guard Set(child.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            }
            self = .conversation(try XenForoConversationReplyAvailability(from: decoder))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    var attachmentUpload: XenForoAttachmentUploadAvailability? {
        switch self { case .thread(let value): value.attachment_upload; case .conversation(let value): value.attachment_upload }
    }
    var resource: XenForoResource {
        switch self {
        case .thread(let available): .thread(available.thread)
        case .conversation(let available): .conversation(available.conversation)
        }
    }
}

// These are source actions and
// receipts, never canonical Comment/Message mutations or a durable outbox.
struct XenForoThreadReplyInput: Encodable, Sendable {
    let generation: String
    let thread: XenForoThreadID
    let url: String
    let source_name: String
    let text: String
    let quote: XenForoPostID?
    var attachments: [WebsiteOutgoingAttachment]? = nil
    let consent_version = "website-server-thread-reply-1"
}

struct XenForoConversationReplyInput: Encodable, Sendable {
    let generation: String
    let conversation: XenForoConversationID
    let url: String
    let source_name: String
    let text: String
    var quote: XenForoConversationMessageID? = nil
    var attachments: [WebsiteOutgoingAttachment]? = nil
    let consent_version = "website-server-conversation-reply-1"
}

enum XenForoReplyFailure: String, Decodable, Equatable, Sendable {
    case unavailable, unsupported, source_rejected
}

enum WebsiteThreadReplyStatus: Decodable, Equatable, Sendable {
    case notSent(XenForoReplyFailure)
    case confirmed(XenForoPostID, url: String)
    case unconfirmed

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
        static let state = Key(stringValue: "state")!
        static let failure = Key(stringValue: "failure")!
        static let post = Key(stringValue: "post")!
        static let url = Key(stringValue: "url")!
        static let value = Key(stringValue: "value")!
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        let keys = Set(fields.allKeys.map(\.stringValue))
        switch try fields.decode(String.self, forKey: .state) {
        case "not_sent" where keys == ["state", "failure"]:
            self = .notSent(try fields.decode(XenForoReplyFailure.self, forKey: .failure))
        case "confirmed" where keys == ["state", "post", "url"]:
            let child = try fields.nestedContainer(keyedBy: Key.self, forKey: .post)
            guard Set(child.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            let post = XenForoPostID(value: try child.decode(String.self, forKey: .value))
            guard post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))) else { throw BasstokTransportError.invalidResponse }
            self = .confirmed(post, url: try fields.decode(String.self, forKey: .url))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        default: throw BasstokTransportError.invalidResponse
        }
    }
}

enum WebsiteConversationReplyStatus: Decodable, Equatable, Sendable {
    case notSent(XenForoReplyFailure)
    case confirmed(XenForoConversationMessageID, url: String)
    case unconfirmed

    private enum Keys: String, CodingKey { case state, failure, message, url }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let fields = try decoder.container(keyedBy: Keys.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        switch try fields.decode(String.self, forKey: .state) {
        case "not_sent" where keys == ["state", "failure"]:
            self = .notSent(try fields.decode(XenForoReplyFailure.self, forKey: .failure))
        case "confirmed" where keys == ["state", "message", "url"]:
            let child = try fields.nestedContainer(keyedBy: WebsiteReplyKey.self, forKey: .message)
            guard Set(child.allKeys.map(\.stringValue)) == ["value"],
                  let key = WebsiteReplyKey(stringValue: "value") else { throw BasstokTransportError.invalidResponse }
            let value = try child.decode(String.self, forKey: key)
            guard value.hasPrefix("convMessage-"), validXenForoID(String(value.dropFirst(12))) else {
                throw BasstokTransportError.invalidResponse
            }
            self = .confirmed(.init(value: value), url: try fields.decode(String.self, forKey: .url))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        default: throw BasstokTransportError.invalidResponse
        }
    }
}

struct WebsiteReplyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

enum WebsiteReplyDestination: Equatable {
    case thread(XenForoThreadID, quote: XenForoPostID?)
    case conversation(XenForoConversationID, quote: XenForoConversationMessageID? = nil)
    var resource: XenForoResource {
        switch self {
        case .thread(let thread, _): .thread(thread)
        case .conversation(let conversation, _): .conversation(conversation)
        }
    }
}

struct WebsiteReplyDraft: Identifiable {
    let id = UUID()
    var destination: WebsiteReplyDestination
    var url: String
    let title: String
    let sourceName: String
    var text = ""
    var attachments: [UploadAttachment] = []
    var attachmentUpload: XenForoAttachmentUploadAvailability? = nil
    var editTooLong = false
    static let textLimit = 16384
}

enum WebsiteReplyPhase: Equatable {
    case editing, posting, notSent(XenForoReplyFailure), unconfirmed(reviewed: Bool), confirmed(WebsiteMessageIdentity, url: String)
    var canEdit: Bool { switch self { case .editing, .notSent: true; default: false } }
}

// Exact public XenForo
// reader vocabulary. Source sign-in and server-only watched lists are distinct.
enum XenForoPageState: String, Codable, CaseIterable, Sendable {
    case ready, needsSignIn = "needs_sign_in", needsInteraction = "needs_interaction", unsupported, unavailable
}

enum XenForoPageKind: String, Codable, CaseIterable, Sendable {
    case none, discussion, privateConversation = "private_conversation", forumIndex = "forum_index"
    case category, forum, conversationIndex = "conversation_index"
    case recentActivity = "recent_activity", memberProfile = "member_profile"
    case search, alerts
}

enum WebsiteReadPresentation: String, Encodable, Sendable { case page, identity, previews, search }

// A visible source contribution, never a client-chosen tooltip endpoint.
enum WebsiteThreadPreviewTarget: Encodable, Hashable, Sendable {
    case thread(String, XenForoThreadID)
    case forumHighlight(String)
    var url: String { switch self { case .thread(let url, _), .forumHighlight(let url): url } }
    private enum Keys: String, CodingKey { case type, url, thread }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(url, forKey: .url)
        switch self {
        case .thread(_, let thread):
            try fields.encode("xenforo_thread", forKey: .type); try fields.encode(thread, forKey: .thread)
        case .forumHighlight: try fields.encode("xenforo_forum_highlight", forKey: .type)
        }
    }
}

// Supplied source text and
// locators are transient presentation, never canonical Account/Member/Asset data.
struct XenForoCommunityIdentity: Decodable, Sendable {
    let name: String
    let description: String?
    let image: String?
    let statistics: [XenForoStatistic]?
    let icon: String?
    private enum Keys: String, CodingKey { case name, description, image, statistics, icon }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: ["name", "description", "image", "statistics", "icon"]) else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        name = try fields.decode(String.self, forKey: .name)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        image = try fields.decodeIfPresent(String.self, forKey: .image)
        statistics = try fields.decodeIfPresent([XenForoStatistic].self, forKey: .statistics)
        icon = try fields.decodeIfPresent(String.self, forKey: .icon)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 256,
              (description?.utf8.count ?? 0) <= 1024, (image?.utf8.count ?? 0) <= 4096,
              (icon?.utf8.count ?? 0) <= 4096, (statistics?.count ?? 0) <= 8 else { throw BasstokTransportError.invalidResponse }
    }
}

struct XenForoViewer: Decodable, Sendable {
    let user_id: String
    let name: String
    let avatar: String?
    private enum Keys: String, CodingKey { case user_id, name, avatar }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: ["user_id", "name", "avatar"]) else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        user_id = try fields.decode(String.self, forKey: .user_id)
        name = try fields.decode(String.self, forKey: .name)
        avatar = try fields.decodeIfPresent(String.self, forKey: .avatar)
        guard validXenForoID(user_id), validWebsitePresentationText(name, maximum: 256), (avatar?.utf8.count ?? 0) <= 4096
        else { throw BasstokTransportError.invalidResponse }
    }
}

enum WebsiteImageTarget: Encodable, Sendable {
    case community
    case forum
    case viewer
    case member(XenForoMemberID)
    case indexEntry(String)
    case postAuthor(XenForoThreadID, XenForoPostID)
    case conversationMessageAuthor(XenForoConversationID, XenForoConversationMessageID)
    private enum Keys: String, CodingKey { case type, thread, post, conversation, message, entry_url, member }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case .community: try fields.encode("xenforo_community", forKey: .type)
        case .viewer: try fields.encode("xenforo_viewer", forKey: .type)
        case .member(let member): try fields.encode("xenforo_member", forKey: .type); try fields.encode(member, forKey: .member)
        case .forum: try fields.encode("xenforo_forum", forKey: .type)
        case .indexEntry(let url):
            try fields.encode("xenforo_index_entry", forKey: .type); try fields.encode(url, forKey: .entry_url)
        case .postAuthor(let thread, let post):
            try fields.encode("xenforo_post_author", forKey: .type)
            try fields.encode(thread, forKey: .thread); try fields.encode(post, forKey: .post)
        case .conversationMessageAuthor(let conversation, let message):
            try fields.encode("xenforo_conversation_message_author", forKey: .type)
            try fields.encode(conversation, forKey: .conversation); try fields.encode(message, forKey: .message)
        }
    }
}

struct WebsiteReaderPage: Decodable, Sendable {
    let state: XenForoPageState
    let url: String
    let kind: XenForoPageKind
    let title: String
    let source_name: String?
    let messages: [WebsiteReaderMessage]
    let previous: String?
    var next: String?
    let warnings: [String]
    var entries: [WebsiteReaderReference]
    let source: WebsiteSource
    let resource: XenForoResource?
    var reply: XenForoReplyAvailability?
    var thread_watch: XenForoThreadWatchAvailability?
    let community: XenForoCommunityIdentity?
    let forum: XenForoForumPresentation?
    let context: WebsiteReaderReference?
    let viewer: XenForoViewer?
    let direct_messages: XenForoConversationIndex?
    var recent_activity: [WebsiteReaderReference]
    let direct_message_previews: [WebsiteReaderReference]
    var forum_highlights: [WebsiteReaderReference]
    let first_post: XenForoPostID?
    let member_profile: XenForoMemberProfile?
    let search: XenForoSearch?
    let alerts: XenForoAlertIndex?
    var read_mode: WebsiteReadMode = .server

    private enum Keys: String, CodingKey { case state, url, kind, title, source_name, messages, previous, next, warnings, entries, source, resource, reply, thread_watch, community, forum, context, viewer, direct_messages, recent_activity, direct_message_previews, forum_highlights, first_post, member_profile, search, alerts, read_mode }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let required: Set<String> = ["state", "url", "kind", "title", "messages", "warnings", "entries", "source"]
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(["source_name", "previous", "next", "resource", "reply", "thread_watch", "community", "forum", "context", "viewer", "direct_messages", "recent_activity", "direct_message_previews", "forum_highlights", "first_post", "member_profile", "search", "alerts", "read_mode"]))
        else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Keys.self)
        read_mode = try fields.decodeIfPresent(WebsiteReadMode.self, forKey: .read_mode) ?? .server
        state = try fields.decode(XenForoPageState.self, forKey: .state)
        url = try fields.decode(String.self, forKey: .url)
        kind = try fields.decode(XenForoPageKind.self, forKey: .kind)
        title = try fields.decode(String.self, forKey: .title)
        source_name = try fields.decodeIfPresent(String.self, forKey: .source_name)
        messages = try fields.decode([WebsiteReaderMessage].self, forKey: .messages)
        previous = try fields.decodeIfPresent(String.self, forKey: .previous)
        next = try fields.decodeIfPresent(String.self, forKey: .next)
        warnings = try fields.decode([String].self, forKey: .warnings)
        entries = try fields.decode([WebsiteReaderReference].self, forKey: .entries)
        source = try fields.decode(WebsiteSource.self, forKey: .source)
        resource = try fields.decodeIfPresent(XenForoResource.self, forKey: .resource)
        search = try fields.decodeIfPresent(XenForoSearch.self, forKey: .search)
        alerts = try fields.decodeIfPresent(XenForoAlertIndex.self, forKey: .alerts)
        if search != nil, state != .ready { throw BasstokTransportError.invalidResponse }
        if alerts != nil || kind == .alerts && state == .ready {
            guard state == .ready, source_name?.isEmpty == false else { throw BasstokTransportError.invalidResponse }
        }
        for entry in entries {
            guard (entry.post == nil && entry.excerpt == nil || kind == .search || kind == .alerts),
                  (entry.alert == nil && entry.unread == nil || kind == .alerts) else { throw BasstokTransportError.invalidResponse }
        }
        member_profile = try fields.decodeIfPresent(XenForoMemberProfile.self, forKey: .member_profile)
        if let profile = member_profile {
            guard state == .ready, kind == .memberProfile, resource == nil, messages.isEmpty, entries.isEmpty, previous == nil, next == nil,
                  validXenForoID(profile.member.value), profile.name == title,
                  validWebsitePresentationText(profile.name, maximum: 256), validWebsitePresentationText(profile.title, maximum: 256),
                  (profile.image?.utf8.count ?? 0) <= 4096, profile.fields.count <= 8,
                  profile.fields.allSatisfy({ validWebsitePresentationText($0.label, maximum: 256) && validWebsitePresentationText($0.value, maximum: 256) })
            else { throw BasstokTransportError.invalidResponse }
        } else if state == .ready && kind == .memberProfile { throw BasstokTransportError.invalidResponse }
        first_post = try fields.decodeIfPresent(XenForoPostID.self, forKey: .first_post)
        if let first_post {
            guard state == .ready, kind == .discussion, case .thread? = resource,
                  messages.contains(where: { $0.source == .post(first_post) }) else { throw BasstokTransportError.invalidResponse }
        }
        reply = try fields.decodeIfPresent(XenForoReplyAvailability.self, forKey: .reply)
        thread_watch = try fields.decodeIfPresent(XenForoThreadWatchAvailability.self, forKey: .thread_watch)
        community = try fields.decodeIfPresent(XenForoCommunityIdentity.self, forKey: .community)
        forum = try fields.decodeIfPresent(XenForoForumPresentation.self, forKey: .forum)
        context = try fields.decodeIfPresent(WebsiteReaderReference.self, forKey: .context)
        viewer = try fields.decodeIfPresent(XenForoViewer.self, forKey: .viewer)
        direct_messages = try fields.decodeIfPresent(XenForoConversationIndex.self, forKey: .direct_messages)
        recent_activity = try fields.decodeIfPresent([WebsiteReaderReference].self, forKey: .recent_activity) ?? []
        direct_message_previews = try fields.decodeIfPresent([WebsiteReaderReference].self, forKey: .direct_message_previews) ?? []
        forum_highlights = try fields.decodeIfPresent([WebsiteReaderReference].self, forKey: .forum_highlights) ?? []
        for (rows, limit) in [(recent_activity, 200), (direct_message_previews, 6), (forum_highlights, 6)] {
            guard rows.count <= limit, Set(rows.map(\.url)).count == rows.count,
                  rows.allSatisfy({ $0.post == nil && $0.alert == nil && $0.unread == nil && $0.excerpt == nil }),
                  rows.isEmpty || state == .ready && kind == .forumIndex else { throw BasstokTransportError.invalidResponse }
        }
        if !direct_message_previews.isEmpty {
            guard direct_messages != nil, source_name?.isEmpty == false,
                  direct_message_previews.allSatisfy({ if case .conversation? = $0.resource { true } else { false } })
            else { throw BasstokTransportError.invalidResponse }
        }
        guard recent_activity.allSatisfy({ if case .conversation? = $0.resource { false } else { true } }),
              forum_highlights.allSatisfy({ if case .conversation? = $0.resource { false } else { true } }) else { throw BasstokTransportError.invalidResponse }
        if let viewer, state != .ready || viewer.name != source_name { throw BasstokTransportError.invalidResponse }
        if direct_messages != nil, state != .ready || source_name?.isEmpty != false { throw BasstokTransportError.invalidResponse }
        if community != nil, state != .ready || kind != .forumIndex { throw BasstokTransportError.invalidResponse }
        if let forum {
            let shape = try raw.superDecoder(forKey: WebsiteReplyKey(stringValue: "forum")!).container(keyedBy: WebsiteReplyKey.self)
            guard state == .ready, kind == .forum || kind == .category,
                  Set(shape.allKeys.map(\.stringValue)).isSubset(of: ["description", "image", "last_topic", "last_author", "statistics"]),
                  validWebsitePresentationText(forum.description, maximum: 1024), (forum.image?.utf8.count ?? 0) <= 4096,
                  validWebsitePresentationText(forum.last_topic, maximum: 256), validWebsitePresentationText(forum.last_author, maximum: 256),
                  (forum.statistics?.count ?? 0) <= 8
            else { throw BasstokTransportError.invalidResponse }
        }
        if let context {
            guard state == .ready, kind == .discussion,
                  context.resource == nil, context.presentation == nil else { throw BasstokTransportError.invalidResponse }
        }
        guard messages.count <= 100, entries.count <= 200,
              Set(messages.map(\.id)).count == messages.count else { throw BasstokTransportError.invalidResponse }
        let attachments = messages.flatMap(\.attachments)
        guard Set(attachments.map(\.attachment)).count == attachments.count else { throw BasstokTransportError.invalidResponse }
        if state != .ready {
            guard messages.isEmpty, entries.isEmpty, resource == nil, source_name == nil, title.isEmpty else { throw BasstokTransportError.invalidResponse }
        }
        for message in messages {
            switch (kind, message.source) {
            case (.discussion, .post), (.privateConversation, .conversationMessage): break
            default: throw BasstokTransportError.invalidResponse
            }
            if let report = message.report {
                guard state == .ready, kind == .discussion, resource == .thread(report.thread),
                      let target = URL(string: report.url), let source = URL(string: url), target.scheme == "https", source.scheme == "https", target.host != nil,
                      target.host?.lowercased() == source.host?.lowercased(), target.port == source.port,
                      target.user == nil, target.password == nil, target.fragment == nil else { throw BasstokTransportError.invalidResponse }
            }
            if let edit = message.post_edit {
                guard state == .ready, kind == .discussion, verifiedSourceName != nil,
                      resource == .thread(edit.thread), message.source == .post(edit.post),
                      validXenForoID(edit.thread.value), edit.post.value.hasPrefix("post-"), validXenForoID(String(edit.post.value.dropFirst(5))), edit.url.utf8.count <= 4096
                else { throw BasstokTransportError.invalidResponse }
            }
            guard message.attachments.count <= 32,
                  Set(message.attachments.map(\.attachment)).count == message.attachments.count else { throw BasstokTransportError.invalidResponse }
            for attachment in message.attachments {
                guard attachment.isListed(on: self)
                else { throw BasstokTransportError.invalidResponse }
            }
        }
        if read_mode == .deviceDocument {
            guard source_name == nil, viewer == nil, direct_messages == nil, direct_message_previews.isEmpty,
                  member_profile == nil, search == nil, alerts == nil, reply == nil, thread_watch == nil,
                  [.none, .forumIndex, .category, .forum, .recentActivity, .discussion].contains(kind),
                  messages.allSatisfy({ $0.author_reference == nil && $0.author_member == nil && $0.avatar == nil &&
                      $0.report == nil && $0.post_edit == nil && $0.post_reaction == nil && $0.attachments.isEmpty && $0.sender == .unverified })
            else { throw BasstokTransportError.invalidResponse }
        }
        if messages.contains(where: { $0.sender != .unverified }) {
            guard state == .ready, kind == .privateConversation, verifiedSourceName != nil,
                  let resource, case .conversation = resource else { throw BasstokTransportError.invalidResponse }
        }
        if let resource {
            switch (kind, resource) {
            case (.discussion, .thread), (.privateConversation, .conversation): break
            default: throw BasstokTransportError.invalidResponse
            }
        }
        if let reply {
            guard state == .ready, verifiedSourceName != nil, resource == reply.resource else { throw BasstokTransportError.invalidResponse }
            switch reply {
            case .thread(let available):
                guard kind == .discussion, validXenForoID(available.thread.value), available.quotable_posts.count <= 100,
                      Set(available.quotable_posts).count == available.quotable_posts.count,
                      available.quotable_posts.allSatisfy({ post in messages.contains { $0.source == .post(post) } })
                else { throw BasstokTransportError.invalidResponse }
            case .conversation(let available):
                guard kind == .privateConversation, validXenForoID(available.conversation.value),
                      available.quotable_messages.count <= 100,
                      Set(available.quotable_messages).count == available.quotable_messages.count,
                      available.quotable_messages.allSatisfy({ child in messages.contains { $0.source == .conversationMessage(child) } })
                else { throw BasstokTransportError.invalidResponse }
            }
        }
        if let watch = thread_watch {
            let rawWatch = try raw.superDecoder(forKey: WebsiteReplyKey(stringValue: "thread_watch")!).container(keyedBy: WebsiteReplyKey.self)
            let rawThread = try rawWatch.superDecoder(forKey: WebsiteReplyKey(stringValue: "thread")!).container(keyedBy: WebsiteReplyKey.self)
            guard Set(rawWatch.allKeys.map(\.stringValue)) == ["thread", "state"], Set(rawThread.allKeys.map(\.stringValue)) == ["value"],
                  state == .ready, kind == .discussion, verifiedSourceName != nil, validXenForoID(watch.thread.value),
                  resource == .thread(watch.thread) else { throw BasstokTransportError.invalidResponse }
        }
    }

    var replyResource: XenForoResource? { reply?.resource }

    // Fill the loaded page in source order, independently of viewport changes.
    // Each request is bounded to twelve unique source-issued targets. Root
    // stories precede Topics, just as they do in the reader; unused alternative
    // highlights and subsequent pages never start optional reads.
    func previewTargets(excluding attempted: Set<String>) -> [WebsiteThreadPreviewTarget] {
        guard state == .ready else { return [] }
        let highlights = kind == .forumIndex && recent_activity.isEmpty ? forum_highlights : []
        let rows = (kind == .forumIndex ? (recent_activity.isEmpty ? highlights : recent_activity) : []) + entries
        var seen: Set<String> = []
        var targets: [WebsiteThreadPreviewTarget] = []
        for entry in rows where !attempted.contains(entry.url) && entry.presentation?.preview == nil {
            guard seen.insert(entry.url).inserted else { continue }
            if highlights.contains(where: { $0.url == entry.url }) {
                targets.append(.forumHighlight(entry.url))
            } else if case .thread(let thread)? = entry.resource,
                      case .thread(let details)? = entry.presentation, details.has_preview == true {
                targets.append(.thread(entry.url, thread))
            }
            if targets.count == 12 { break }
        }
        return targets
    }

    var verifiedSourceName: String? {
        guard state == .ready, let source_name, !source_name.isEmpty else { return nil }
        return source_name
    }

    var emptyIndexTitle: String? {
        guard state == .ready, messages.isEmpty, entries.isEmpty else { return nil }
        switch kind {
        case .forumIndex, .category: return "No labels"
        case .forum, .recentActivity: return "No posts"
        case .conversationIndex: return "No direct messages"
        case .search: return "No results"
        case .alerts: return "You’re all caught up"
        case .none, .discussion, .privateConversation, .memberProfile: return nil
        }
    }

    func messageForReadPosition(_ visibleMessage: String?) -> String? {
        guard state == .ready, let message = visibleMessage ?? messages.first?.id,
              messages.contains(where: { $0.id == message }) else { return nil }
        return message
    }

    // Restore only an exact child of
    // this admitted source page; viewport feedback remains a separate hint.
    func restoredPrivateMessage(from positions: [LinkedWebsitePosition]) -> XenForoConversationMessageID? {
        let matching = positions.filter { $0.url == url }
        guard state == .ready, kind == .privateConversation, matching.count == 1,
              case .conversationMessage(let child) = matching[0].message,
              messages.contains(where: { $0.source == .conversationMessage(child) }) else { return nil }
        return child
    }
}

enum WebsiteBrowserConsent: String, Encodable, Sendable {
    case signedInSession = "website-server-read-1"
    case browserAccess = "website-server-browser-access-1"
    case deviceDocument = "website-device-document-1"
}

struct WebsiteAuthorizationInput: Encodable, Sendable {
    let generation: String
    let consent_version: WebsiteBrowserConsent
    let cookies: [WebsiteSessionCookie]
    let url: String
}

struct WebsiteReaderContext: Equatable {
    let id = UUID()
    let fence: AppState.PresentationPublicationFence
    let scope: PersonalPresentation.Scope
    let tab: AppTab

    @MainActor init(state: AppState) {
        fence = state.presentationPublicationFence()
        scope = state.personalPresentationScope
        tab = state.selectedTab
    }

    @MainActor func permitsRetention(in state: AppState) -> Bool {
        LinkedWebsiteAvailability.enabled && state.canPublishPresentation(fence) && scope == state.personalPresentationScope &&
            state.isAuthenticated && !state.accountPresentationUnavailable
    }

    @MainActor func permitsPublication(in state: AppState) -> Bool {
        permitsRetention(in: state) && tab == state.selectedTab
    }
}

struct WebsiteNotificationRequest: Equatable {
    let target: WebsiteNotificationTarget
    let authorizationID: UUID
}

struct WebsiteNotificationRoute: Hashable {
    let target: WebsiteNotificationTarget
    let authorizationID: UUID
}

// Resolve again inside the owning Messages stack. A navigation value carries
// no source credential and cannot publish after its admitted scope changes.
struct WebsiteNotificationDestination: View {
    let route: WebsiteNotificationRoute
    @Environment(AppState.self) private var state
    @State private var link: LinkedWebsite?
    @State private var context: WebsiteReaderContext?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let link, let context, context.permitsPublication(in: state),
               state.sessionAuthorizationContextID == route.authorizationID {
                LinkedWebsiteReaderView(link: link, initialURL: route.target.url, admittedScope: context.scope,
                    owner: notificationReader(link: link, context: context), expectedResource: route.target.resource,
                    retainOwner: state.retainWebsiteReader)
            } else if unavailable {
                ContentUnavailableView(localized("This update is unavailable"), systemImage: "globe")
            } else {
                ProgressView().accessibilityLabel(localized("Loading"))
            }
        }
        .task(id: route) {
            let admitted = WebsiteReaderContext(state: state)
            guard route.target.isValid, route.authorizationID == state.sessionAuthorizationContextID,
                  admitted.permitsPublication(in: state) else { unavailable = true; return }
            do {
                let links = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.linkedWebsites()
                }
                guard !Task.isCancelled, route.authorizationID == state.sessionAuthorizationContextID,
                      admitted.permitsPublication(in: state),
                      let selected = links.first(where: { $0.id == route.target.link_id && $0.generation == route.target.generation }),
                      selected.hasVerifiedWebsiteIdentity,
                      websiteReaderAddress(route.target.url, baseURL: selected.base_url) == route.target.url else {
                    if !Task.isCancelled { unavailable = true }
                    return
                }
                context = admitted
                link = selected
            } catch {
                if !Task.isCancelled, admitted.permitsPublication(in: state) { unavailable = true }
            }
        }
    }
    private func notificationReader(link: LinkedWebsite, context: WebsiteReaderContext) -> WebsiteReaderOwner {
        if case .conversation(let conversation) = route.target.resource {
            return state.retainedWebsiteConversationReader(link: link, context: context, conversation: conversation)
        }
        return state.retainedWebsiteReader(link: link, context: context)
    }

}

struct LinkedWebsiteList {
    private var scope: PersonalPresentation.Scope?
    private var links: [LinkedWebsite] = []

    func items(in current: PersonalPresentation.Scope) -> [LinkedWebsite] {
        scope == current ? links : []
    }

    mutating func store(_ value: [LinkedWebsite], in current: PersonalPresentation.Scope) {
        links = Array(value.prefix(8))
        scope = current
    }

    mutating func invalidate(outside current: PersonalPresentation.Scope) {
        guard scope != current else { return }
        links = []
        scope = nil
    }
}

func websiteReaderAddress(_ value: String, baseURL: String) -> String? {
    let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.utf8.count <= 4096,
          let base = URLComponents(string: baseURL),
          var target = URLComponents(string: value.contains("://") ? value : "https://" + value),
          target.scheme == "https", target.host == base.host,
          (target.port ?? 443) == (base.port ?? 443), target.user == nil, target.password == nil,
          target.percentEncodedPath.hasPrefix(base.percentEncodedPath) else { return nil }
    target.fragment = nil
    return target.url?.absoluteString
}


// Each row opens an existing concrete service. This catalogue owns no service
// state, installation, purchase, or authority of its own.
struct AddToBasstokSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Section(localized("Add to Basstok")) {
            MailboxAccountProviderRows()
            NavigationLink(value: AccountNavigationDestination.settings(.addBasstok)) {
                AccountProviderRowLabel("Basstok") { BasstokBrandAvatar(size: 28) }
            }.accessibilityIdentifier("catalogue-add-basstok")
            if LinkedWebsiteAvailability.enabled {
                NavigationLink(value: AccountNavigationDestination.settings(.addXenForo)) {
                    AccountProviderRowLabel("XenForo") {
                        Image("XenForoMark").renderingMode(.original).resizable().scaledToFit()
                            .frame(width: 28, height: 28)
                    }
                }
                .disabled(state.connectedWebsites.count >= 8)
                .accessibilityIdentifier("catalogue-add-xenforo")
            }
        }
    }
}

struct LinkedWebsiteEntryView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var opened: LinkedWebsite?
    @State private var openedURL = ""
    @State private var openedOwner: WebsiteReaderOwner?
    @State private var context: WebsiteReaderContext?
    var retainOwner: ((WebsiteReaderOwner) -> Void)? = nil
    var initialAddress = ""
    let admittedScope: PersonalPresentation.Scope
    var close: (() -> Void)? = nil

    var body: some View {
        Group {
            if !LinkedWebsiteAvailability.enabled {
                EmptyView()
            } else if let opened {
                LinkedWebsiteReaderView(link: opened, initialURL: openedURL, admittedScope: admittedScope, close: close, owner: openedOwner, retainOwner: retainOwner)
            } else if let context {
                WebsiteNativeSignInView(entry: .connection(context, address: initialAddress), cancelled: {
                    if let close { close() } else { dismiss() }
                }, selectedDiscussion: { link, url in
                    guard context.permitsPublication(in: state) else { return }
                    complete(link, url: url)
                }, deviceFinished: { link, browser in
                    guard context.permitsPublication(in: state) else { return }
                    complete(link, url: link.base_url, browser: browser)
                }, finished: { link, page in
                    guard context.permitsPublication(in: state) else { return }
                    complete(link, url: page.url, page: page)
                })
                .navigationBarBackButtonHidden()
            } else {
                ProgressView().accessibilityLabel(localized("Loading"))
            }
        }
        .onAppear {
            guard admittedScope == state.personalPresentationScope else { invalidate(); return }
            if context == nil { context = WebsiteReaderContext(state: state) }
        }
        .onChange(of: state.presentationPublicationFence()) { invalidate() }
        .onChange(of: state.personalPresentationScope) { invalidate() }
    }

    private func complete(_ link: LinkedWebsite, url: String, page: WebsiteReaderPage? = nil,
                          browser: WebsiteBrowserSession? = nil) {
        guard let context, context.permitsPublication(in: state) else { return }
        let owner = state.retainedWebsiteReader(link: link, context: context)
        if let browser { owner.deviceBrowser = browser }
        if let page { owner.remember(.init(page: page, attempts: [:])); owner.rememberIdentity(page) }
        state.retainWebsiteReader(owner); retainOwner?(owner)
        state.websiteConnectionChanged(link)
        openedOwner = owner; openedURL = url; opened = link
    }

    private func invalidate() {
        context = nil; opened = nil; openedURL = ""
        dismiss()
    }
}

extension LinkedWebsite: Hashable {
    static func == (left: LinkedWebsite, right: LinkedWebsite) -> Bool { left.id == right.id && left.generation == right.generation }
    func hash(into hasher: inout Hasher) { hasher.combine(id); hasher.combine(generation) }
}

// The Messages stack owns this captured navigation value after its source row
// disappears. It carries references and the original admission, never a page.
struct WebsiteReaderEntryRoute: Hashable {
    let target: MessagesEntryTarget
    let link: LinkedWebsite
    let initialURL: String
    let context: WebsiteReaderContext

    @MainActor init?(entry: MessagesRootEntry, state: AppState) {
        guard LinkedWebsiteAvailability.enabled, MessagesFilingPresentation.allowed(state),
              let link = entry.website else { return nil }
        switch entry.target {
        case .website(let id): guard id == link.id else { return nil }
        case .xenforoConversation(let target):
            guard target.link_id == link.id, target.generation == link.generation, entry.sourceURL != nil else { return nil }
        default: return nil
        }
        target = entry.target
        self.link = link
        if case .website = entry.target { initialURL = link.base_url }
        else { initialURL = entry.sourceURL ?? link.base_url }
        context = WebsiteReaderContext(state: state)
    }

    var resource: XenForoResource? {
        switch target {
        case .xenforoConversation(let target): .conversation(target.conversation)
        default: nil
        }
    }

    // SwiftUI rebuilds this value for the same row. Navigation identity follows
    // the qualified target and authority; the captured context nonce continues
    // to fence its concrete reader owner and operations.
    static func == (left: Self, right: Self) -> Bool {
        left.target == right.target && left.link == right.link && left.link.base_url == right.link.base_url &&
            left.initialURL == right.initialURL && left.context.fence == right.context.fence &&
            left.context.scope == right.context.scope && left.context.tab == right.context.tab
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(target); hasher.combine(link); hasher.combine(link.base_url); hasher.combine(initialURL)
        hasher.combine(context.fence.generation); hasher.combine(context.fence.sessionAuthorizationContextID)
        hasher.combine(context.scope.revision); hasher.combine(context.tab)
    }
}

// One owner is shared by the native navigation destinations. Each destination
// revalidates its page on return under this same fence. Communities may retain
// this bounded read owner across reopening; source/privacy loss retires it.
@MainActor @Observable
final class WebsiteReaderOwner {
    private(set) var link: LinkedWebsite
    private(set) var context: WebsiteReaderContext?
    var deviceBrowser: WebsiteBrowserSession?
    // Exact private editor workspace; never carries a device-document browser.
    var conversationWorkspace: XenForoConversationID?
    private(set) var retired = false
    private(set) var sourcePresentationIdentity = UUID()
    var discussionCreation: WebsiteDiscussionCreationOwner?
    var availableConversationCreation: XenForoConversationCreationAvailability?
    var conversationCreationCheckedAt: Date?
    var conversationCreation: WebsiteConversationCreationOwner?
    private(set) var replyDraft: WebsiteReplyDraft?
    private(set) var postEdit: WebsitePostEditDraft?
    private var postEditOperation: Task<Void, Never>?
    private(set) var replyPhase: WebsiteReplyPhase = .editing
    private var replyOperation: Task<Void, Never>?
    private(set) var threadWatch: WebsiteThreadWatchPresentation?
    private var watchOperation: Task<Void, Never>?
    private(set) var attachmentPreview: WebsiteAttachmentPreview?
    private var attachmentOperation: Task<Void, Never>?
    var changingWatch: Bool { threadWatch?.isChanging == true }

    // Read presentation only;
    // availability is a display hint; source actions still use fresh Engine
    // admission. Credentials and one-use preparations never enter this value.
    struct SavedPage {
        var page: WebsiteReaderPage
        var attempts: [String: Date]
        var savedAt = Date()
        var conversationCreation: XenForoConversationCreationAvailability?
        var creationCheckedAt: Date?
        var channelTopics: WebsiteChannelTopics?
    }
    private var savedPages: [SavedPage] = []
    private var currentPageURL: String?
    private(set) var identityPage: WebsiteReaderPage?
    private var identityCheckedAt: Date?
    private(set) var identityReadRevision = 0
    private var unsupportedSearchURL: String?

    func availableSearch(on page: WebsiteReaderPage) -> XenForoSearch? {
        guard !retired, page.state == .ready, page.source_name == link.source_name,
              let search = page.search, search.url != unsupportedSearchURL else { return nil }
        return search
    }

    func receiveSearchAvailability(_ page: WebsiteReaderPage, for search: XenForoSearch) {
        guard !retired, websiteReaderAddress(search.url, baseURL: link.base_url) == search.url else { return }
        if page.state == .unsupported { unsupportedSearchURL = search.url }
        else if page.state == .ready, page.kind == .search, page.source_name == link.source_name,
                unsupportedSearchURL == search.url { unsupportedSearchURL = nil }
    }

    func refreshSearchAvailability() { unsupportedSearchURL = nil }

    // Pixels belong to the existing link/source owner, not a particular row or
    // page. An actual numeric person and supplied locator can be reused across
    // viewer, Thread and Post controls; unqualified images stay resource-local.
    enum ImageIdentity: Hashable {
        case community(icon: String?, banner: String?)
        case person(String, String)
        case forum(String, String)
        case entry(String, String)
        case author(WebsiteMessageIdentity, String)
    }
    private struct ImageRead {
        let identity: ImageIdentity
        let image: CGImage?
        let checkedAt: Date
    }
    private var imageReads: [ImageRead] = []
    private var imageOperation: (id: UUID, task: Task<Void, Error>)?

    func imageIdentity(_ target: WebsiteImageTarget, on page: WebsiteReaderPage) -> ImageIdentity? {
        guard page.state == .ready, page.source_name == link.source_name else { return nil }
        switch target {
        case .community:
            // Identity-only roots do not resolve the manifest. The existing
            // community-image endpoint does, including manifest-only branding.
            guard page.url == link.base_url, let identity = page.community else { return nil }
            return .community(icon: identity.icon, banner: identity.image)
        case .viewer:
            guard let viewer = page.viewer, let locator = viewer.avatar else { return nil }
            return .person(viewer.user_id, locator)
        case .member(let member):
            guard let profile = page.member_profile, profile.member == member, let locator = profile.image else { return nil }
            return .person(member.value, locator)
        case .forum:
            return page.forum?.image.map { .forum(page.url, $0) }
        case .indexEntry(let url):
            guard let row = (page.entries + page.recent_activity + page.forum_highlights).first(where: { $0.url == url }),
                  let locator = row.presentation?.image else { return nil }
            if let person = row.presentation?.authorReference, validXenForoID(person) { return .person(person, locator) }
            return .entry(url, locator)
        case .postAuthor(let thread, let post):
            guard page.resource == .thread(thread) else { return nil }
            return authorImageIdentity(.post(post), on: page)
        case .conversationMessageAuthor(let conversation, let message):
            guard page.resource == .conversation(conversation) else { return nil }
            return authorImageIdentity(.conversationMessage(message), on: page)
        }
    }

    private func authorImageIdentity(_ source: WebsiteMessageIdentity, on page: WebsiteReaderPage) -> ImageIdentity? {
        guard let author = page.messages.first(where: { $0.source == source }), let locator = author.avatar else { return nil }
        if let person = author.author_reference, validXenForoID(person) { return .person(person, locator) }
        return .author(source, locator)
    }

    func image(_ target: WebsiteImageTarget, on page: WebsiteReaderPage) -> CGImage? {
        guard !retired, let identity = imageIdentity(target, on: page) else { return nil }
        return retainedImage(identity)
    }

    private func conversationParticipantIdentity(_ person: XenForoConversationParticipant) -> ImageIdentity? {
        guard let profile = person.profile,
              websiteReaderAddress(profile.url, baseURL: link.base_url) == profile.url else { return nil }
        // The member-image endpoint proves the profile and retrieves its image
        // in one read; no profile JSON round trip or guessed binary URL.
        return .person(profile.member.value, profile.url)
    }

    func conversationParticipantImage(_ person: XenForoConversationParticipant) -> CGImage? {
        guard !retired else { return nil }
        return conversationParticipantIdentity(person).flatMap(retainedImage)
    }

    func readConversationImages(_ entry: MessagesRootEntry, in state: AppState,
                                sourceAccessLost: @escaping @MainActor () -> Void) async throws {
        guard entry.website == link, entry.website?.base_url == link.base_url,
              entry.website?.source_name == link.source_name, entry.conversationIndex != nil else { return }
        let people = Array((entry.conversation?.participants ?? []).prefix(3))
        try await withImageOperation(in: state) { [self] admitted, selected, presentation in
            @MainActor func current() -> Bool {
                !Task.isCancelled && !retired && context == admitted && admitted.permitsPublication(in: state) &&
                    link == selected && sourcePresentationIdentity == presentation
            }
            // One retained root identity/logo per website, shared by every row.
            // Identity presentation never expands the private inbox or bodies.
            if identityCheckedAt.map({ Date().timeIntervalSince($0) < 300 }) != true {
                do {
                    let page = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                        try await api.readLinkedWebsite(selected, url: selected.base_url, presentation: .identity)
                    }
                    guard current() else { return }
                    if page.state == .needsSignIn || page.state == .ready && page.source_name != selected.source_name {
                        clearSourceEditing()
                        sourceAccessLost()
                        return
                    }
                    // A challenge blocks this optional read, not proven access.
                    if page.state == .needsInteraction { return }
                    if page.state == .ready { rememberIdentity(page) }
                } catch let error as BasstokAPIError where [401, 403, 404, 421].contains(error.status) { throw error }
                catch { /* Retain identity and continue optional participant photos. */ }
            }
            if let page = identityPage, let identity = imageIdentity(.community, on: page) {
                do { try await performImageRead(.community, pageURL: selected.base_url, identity: identity,
                    admitted: admitted, selected: selected, presentation: presentation, in: state) }
                catch let error as BasstokAPIError where [401, 403, 404, 421].contains(error.status) { throw error }
                catch { /* Optional logo failure must not hide proven participant photos. */ }
            }
            for person in people {
                guard current() else { return }
                guard let profile = person.profile, let identity = conversationParticipantIdentity(person) else { continue }
                do { try await performImageRead(.member(profile.member), pageURL: profile.url, identity: identity,
                    admitted: admitted, selected: selected, presentation: presentation, in: state) }
                catch let error as BasstokAPIError where [401, 403, 404, 421].contains(error.status) { throw error }
                catch { /* Each unavailable photo keeps that person's own fallback. */ }
            }
        }
    }

    private func retainedImage(_ identity: ImageIdentity) -> CGImage? {
        // A different supplied size/locator is still this proven source person.
        // Keep their known photo while that exact new locator is checked. A
        // completed no-photo response for the locator overrides this fallback.
        if let exact = imageReads.first(where: { $0.identity == identity }) { return exact.image }
        return imageReads.first {
            guard $0.image != nil else { return false }
            switch (identity, $0.identity) {
            case (.person(let person, _), .person(let other, _)): return person == other
            // This reader is scoped to one exact link/generation/source. A
            // raw root omitting manifest metadata is not a removed logo.
            case (.community, .community): return true
            default: return false
            }
        }?.image
    }

    func authorImages(on page: WebsiteReaderPage) -> [WebsiteMessageIdentity: CGImage] {
        guard !retired, page.state == .ready, page.source_name == link.source_name else { return [:] }
        return Dictionary(uniqueKeysWithValues: page.messages.compactMap { message in
            guard let identity = authorImageIdentity(message.source, on: page),
                  let image = retainedImage(identity) else { return nil }
            return (message.source, image)
        })
    }

    private func rememberImage(_ image: CGImage?, identity: ImageIdentity) {
        imageReads.removeAll {
            if case .community = identity, case .community = $0.identity { return true }
            return $0.identity == identity
        }
        imageReads.insert(.init(identity: identity, image: image, checkedAt: Date()), at: 0)
        // One total decoded-byte bound, without charging duplicate references
        // in every saved page. Successful unsupported/no-image reads are bounded too.
        var remaining = 4 * 1024 * 1024
        imageReads = Array(imageReads.prefix(64)).filter { read in
            let bytes = read.image.map { $0.bytesPerRow * $0.height } ?? 0
            guard bytes <= remaining else { return false }
            remaining -= bytes; return true
        }
    }

    func readImage(_ target: WebsiteImageTarget, on page: WebsiteReaderPage, in state: AppState) async throws {
        guard !retired, let admitted = context, admitted.permitsPublication(in: state),
              let identity = imageIdentity(target, on: page) else { return }
        try await readImage(target, pageURL: page.url, identity: identity, in: state)
    }

    private func readImage(_ target: WebsiteImageTarget, pageURL: String, identity: ImageIdentity, in state: AppState) async throws {
        try await withImageOperation(in: state) { [self] admitted, selected, presentation in
            try await performImageRead(target, pageURL: pageURL, identity: identity, admitted: admitted,
                selected: selected, presentation: presentation, in: state)
        }
    }

    private func withImageOperation(in state: AppState,
        perform: @escaping @MainActor (WebsiteReaderContext, LinkedWebsite, UUID) async throws -> Void) async throws {
        // Engine owns one optional source operation per website. Visible rows
        // share this existing reader and await their turn without racing it.
        guard !retired, let admitted = context, admitted.permitsPublication(in: state) else { return }
        let selected = link
        let presentation = sourcePresentationIdentity
        let previous = imageOperation?.task
        let id = UUID()
        let operation = Task {
            if let previous { _ = try? await previous.value }
            try Task.checkCancellation()
            guard !retired, context == admitted, admitted.permitsPublication(in: state),
                  link == selected, sourcePresentationIdentity == presentation else { return }
            try await perform(admitted, selected, presentation)
        }
        imageOperation = (id, operation)
        defer { if imageOperation?.id == id { imageOperation = nil } }
        try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
    }

    private func performImageRead(_ target: WebsiteImageTarget, pageURL: String, identity: ImageIdentity,
                                 admitted: WebsiteReaderContext, selected: LinkedWebsite, presentation: UUID,
                                 in state: AppState) async throws {
        func current() -> Bool {
            !Task.isCancelled && !retired && context == admitted && admitted.permitsPublication(in: state) &&
                link == selected && sourcePresentationIdentity == presentation
        }
        guard current() else { return }
        if let read = imageReads.first(where: { $0.identity == identity }), Date().timeIntervalSince(read.checkedAt) < 300 { return }
        do {
            let data = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.readWebsiteImage(selected, pageURL: pageURL, target: target)
            }
            guard current() else { return }
            guard let image = attachmentThumbnail(data, maximumPixelSize: 128) else { throw BasstokTransportError.invalidResponse }
            rememberImage(image, identity: identity)
        } catch {
            guard current() else { return }
            if let error = error as? BasstokAPIError {
                if error.status == 409 && error.code == "update_in_progress" { throw error }
                if error.status == 400 { rememberImage(nil, identity: identity); return }
                if [401, 403, 404, 421].contains(error.status) { clearSourceEditing(); throw error }
            }
            // Failure is not a no-photo response. Keep known pixels while
            // bounding another attempt; explicit Refresh can try again.
            let previous = retainedImage(identity)
            rememberImage(previous, identity: identity)
            throw error
        }
    }

    func refreshImages() {
        imageReads = imageReads.map { .init(identity: $0.identity, image: $0.image, checkedAt: .distantPast) }
    }

    func refreshIdentity() {
        refreshImages()
        identityCheckedAt = nil
        identityReadRevision += 1
    }

    func rememberIdentity(_ page: WebsiteReaderPage) {
        guard !retired, page.url == link.base_url, page.state == .ready, page.source_name == link.source_name else { return }
        identityPage = page
        identityCheckedAt = Date()
    }

    func savedPage(_ url: String) -> SavedPage? {
        guard !retired else { return nil }
        return savedPages.first { $0.page.url == url }
    }

    func remember(_ value: SavedPage) {
        guard !retired, value.page.state == .ready, value.page.source_name == link.source_name else { return }
        if case .confirmed = replyPhase, value.page.resource == replyDraft?.destination.resource { return }
        guard value.page.messages.reduce(0, { $0 + $1.body.utf8.count }) <= 1_048_576 else { return }
        var value = value
        if case .finished(let thread, .confirmed(_, let current, _))? = threadWatch,
           value.page.resource == .thread(thread) { value.page.thread_watch = .init(thread: thread, state: current) }
        savedPages.removeAll { $0.page.url == value.page.url }
        savedPages.insert(value, at: 0)
        if savedPages.count > 4 { savedPages.removeLast(savedPages.count - 4) }
    }

    func isCurrent(_ page: WebsiteReaderPage) -> Bool { currentPageURL == page.url }
    func beginPageRead(_ url: String) { currentPageURL = nil }

    // A fetched excerpt belongs to the proven Thread, not a freshness timer or
    // its latest reply. Only a real read containing the source-proven original
    // Post can replace it. No detail read is started to obtain this fact.
    private func originalExcerpt(on page: WebsiteReaderPage) -> String? {
        guard let first = page.first_post, let message = page.messages.first(where: { $0.source == .post(first) }) else { return nil }
        let text = String(memberMarkdown(message.body, baseURL: URL(string: link.base_url)).characters)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var bounded = String(text.prefix(512))
        while bounded.utf8.count > 512 { bounded.removeLast() }
        return bounded.isEmpty ? nil : bounded
    }

    // A collected row can adopt the actual opening body already read by this
    // same source owner. A returned reference with nil preview means a proven
    // empty body; nil reference means no retained original-Post proof.
    func originalPostPreview(for reference: WebsiteReaderReference) -> WebsiteReaderReference? {
        guard !retired, case .thread? = reference.resource,
              let page = savedPages.first(where: {
                  $0.page.resource == reference.resource && $0.page.source_name == link.source_name &&
                  $0.page.first_post != nil
              })?.page, let first = page.first_post,
              let message = page.messages.first(where: { $0.source == .post(first) }) else { return nil }
        var result = reference
        if case .thread(var details)? = result.presentation {
            details.preview = originalExcerpt(on: page)
            result.presentation = .thread(details)
        } else {
            result.presentation = .thread(.init(author: message.author_name, author_reference: message.author_reference,
                last_author: nil, created_at: message.created_at, updated_at: nil,
                preview: originalExcerpt(on: page), image: message.avatar, has_preview: nil))
        }
        return result
    }

    // A tooltip already admitted by this same bounded reader can also fill
    // Today's exact Thread. It is presentation, not proof of reading Post #1.
    func listedPostPreview(for reference: WebsiteReaderReference) -> WebsiteReaderReference? {
        guard !retired, case .thread? = reference.resource,
              websiteReaderAddress(reference.url, baseURL: link.base_url) == reference.url else { return nil }
        for saved in savedPages where saved.page.state == .ready && saved.page.source_name == link.source_name {
            let rows = saved.page.entries + saved.page.recent_activity + saved.page.forum_highlights
            guard let supplied = rows.first(where: {
                $0.resource == reference.resource && $0.presentation?.preview != nil
            }), case .thread(let old)? = supplied.presentation else { continue }
            var result = reference
            if case .thread(var details)? = result.presentation {
                details.preview = old.preview
                result.presentation = .thread(details)
            } else { result.presentation = supplied.presentation }
            return result
        }
        return nil
    }

    func mergingPreviews(from source: WebsiteReaderPage, into current: WebsiteReaderPage,
                         requested: Set<String>) -> WebsiteReaderPage {
        guard !retired, current.state == .ready, source.state == .ready,
              current.url == source.url, current.kind == source.kind, current.resource == source.resource,
              current.source_name == link.source_name,
              source.source_name == link.source_name else { return current }
        var result = current
        func merge(_ rows: inout [WebsiteReaderReference], from supplied: [WebsiteReaderReference], highlights: Bool = false) {
            for position in rows.indices where requested.contains(rows[position].url) {
                guard let offered = supplied.first(where: { $0.url == rows[position].url && $0.label == rows[position].label }) else { continue }
                if highlights {
                    // The exact source highlight re-proves its Thread. A plain
                    // navigation link elsewhere on the page cannot shadow it.
                    rows[position].resource = offered.resource
                    rows[position].presentation = offered.presentation
                } else if offered.resource == rows[position].resource,
                          case .thread(let details)? = offered.presentation {
                    rows[position].presentation = .thread(details)
                }
            }
        }
        merge(&result.entries, from: source.entries)
        merge(&result.recent_activity, from: source.recent_activity)
        merge(&result.forum_highlights, from: source.forum_highlights, highlights: true)
        return result
    }

    func reusingPreviews(on value: WebsiteReaderPage, explicit: Bool = false) -> SavedPage {
        var result = SavedPage(page: value, attempts: [:])
        guard value.state == .ready, value.source_name == link.source_name else { return result }
        currentPageURL = value.url
        let now = Date()
        rememberIdentity(value)
        if explicit { refreshImages() }
        if value.first_post != nil {
            let excerpt = originalExcerpt(on: value)
            for index in savedPages.indices {
                var attempts = savedPages[index].attempts
                func update(_ rows: inout [WebsiteReaderReference]) {
                    for row in rows.indices where rows[row].resource == value.resource {
                        if case .thread(var details)? = rows[row].presentation {
                            details.preview = excerpt; rows[row].presentation = .thread(details)
                            attempts[rows[row].url] = now
                        }
                    }
                }
                // Copy before mutation so the attempt and row edits do not
                // overlap access to the same array element.
                var saved = savedPages[index]
                update(&saved.page.entries); update(&saved.page.recent_activity); update(&saved.page.forum_highlights)
                saved.attempts = attempts
                savedPages[index] = saved
            }
        }
        func sameThread(_ a: WebsiteReaderReference, _ b: WebsiteReaderReference, overview: Bool) -> Bool {
            if overview && a.resource == nil { return a.url == b.url && a.label == b.label }
            guard case .thread? = a.resource else { return false }
            return a.resource == b.resource
        }
        var reusedAttempts: [String: Date] = [:]
        func reuse(_ rows: inout [WebsiteReaderReference], overview: Bool = false) {
            for index in rows.indices {
                let entry = rows[index]
                var retained = false
                for saved in savedPages where saved.page.source_name == value.source_name {
                    let candidates = saved.page.entries + saved.page.recent_activity + saved.page.forum_highlights
                    guard let prior = candidates.first(where: { candidate in
                        guard sameThread(entry, candidate, overview: overview), case .thread(let details)? = candidate.presentation else { return false }
                        return details.preview != nil || savedPages.contains(where: { saved in
                            saved.page.resource == candidate.resource && saved.page.first_post != nil
                        })
                    }),
                          case .thread(let old)? = prior.presentation
                    else { continue }
                    reusedAttempts[entry.url] = saved.attempts[prior.url] ?? now
                    if case .thread(var details)? = entry.presentation {
                        details.preview = old.preview; rows[index].presentation = .thread(details)
                    } else if overview {
                        rows[index].resource = prior.resource; rows[index].presentation = prior.presentation
                    }
                    retained = true
                    break
                }
                if !retained, entry.presentation?.preview != nil { reusedAttempts[entry.url] = now }
            }
        }
        reuse(&result.page.entries); reuse(&result.page.recent_activity, overview: true); reuse(&result.page.forum_highlights, overview: true)
        result.attempts = reusedAttempts
        if !explicit, let previous = savedPage(value.url), now.timeIntervalSince(previous.savedAt) < 300,
           value.kind == .conversationIndex, previous.page.source_name == value.source_name {
            result.conversationCreation = previous.conversationCreation
            result.creationCheckedAt = previous.creationCheckedAt
        }
        return result
    }

    func invalidateDetail(for resource: XenForoResource) {
        for index in savedPages.indices where savedPages[index].page.resource == resource {
            savedPages[index].savedAt = .distantPast
        }
    }

    // Leaving the reading stack must not keep hidden files/actions alive just
    // because its bounded read presentation is retained by Communities.
    func leaveReadingStack() {
        clearAttachment(); clearWatch(); clearReply(); clearPostEdit()
        discussionCreation?.retire(); discussionCreation = nil
        conversationCreation?.retire(); conversationCreation = nil; availableConversationCreation = nil; conversationCreationCheckedAt = nil
        currentPageURL = nil
    }

    init(link: LinkedWebsite) { self.link = link }

    init(link: LinkedWebsite, admittedUnder context: WebsiteReaderContext) {
        self.link = link
        self.context = context
    }

    func admit(in state: AppState, scope: PersonalPresentation.Scope) -> WebsiteReaderContext? {
        guard !retired else { return nil }
        guard scope == state.personalPresentationScope else { retire(); return nil }
        if context == nil { context = WebsiteReaderContext(state: state) }
        guard let context, context.permitsRetention(in: state) else { retire(); return nil }
        return context.permitsPublication(in: state) ? context : nil
    }

    // A deliberate entry in another surface rebinds publication only. Preserve
    // the exact device browser and bounded source reads; old callbacks retain
    // their former context and can no longer publish through this owner.
    func enter(under admitted: WebsiteReaderContext, in state: AppState) {
        guard !retired, context?.permitsRetention(in: state) == true,
              admitted.permitsPublication(in: state), context?.tab != admitted.tab else { return }
        leaveReadingStack()
        context = admitted
    }

    func replace(_ value: LinkedWebsite, under admitted: WebsiteReaderContext) -> Bool {
        guard !retired, context == admitted, value.id == link.id, value.base_url == link.base_url else { return false }
        if value.generation != link.generation || value.source_name != link.source_name || value.read_mode != link.read_mode {
            deviceBrowser?.close(); deviceBrowser = nil
            clearSourceEditing()
        }
        link = value
        return true
    }

    // An explicit source expiry cannot keep an old source's editing authority.
    // The current reader/context remains available for ordinary sign-in.
    func clearSourceEditing() {
        unsupportedSearchURL = nil
        sourcePresentationIdentity = UUID()
        savedPages = []; currentPageURL = nil; identityPage = nil; identityCheckedAt = nil; imageReads = []
        clearAttachment(); clearWatch(); clearReply(); clearPostEdit()
        discussionCreation?.retire(); discussionCreation = nil
        conversationCreation?.retire(); conversationCreation = nil; availableConversationCreation = nil; conversationCreationCheckedAt = nil
    }

    func retire() {
        deviceBrowser?.close(); deviceBrowser = nil
        unsupportedSearchURL = nil
        sourcePresentationIdentity = UUID()
        savedPages = []; currentPageURL = nil; identityPage = nil; identityCheckedAt = nil; imageReads = []
        clearAttachment()
        retired = true; context = nil; clearWatch(); clearReply(); clearPostEdit(); discussionCreation?.retire(); discussionCreation = nil
        conversationCreation?.retire(); conversationCreation = nil; availableConversationCreation = nil; conversationCreationCheckedAt = nil
    }

    // Only an explicitly retryable
    // read-admission conflict may repeat, under the same owner and total budget.
    // Authoring and source sign-in operations never enter this path.
    func readPage(_ url: String, resource: XenForoResource?, member: XenForoMemberID? = nil, post: XenForoPostID? = nil, searchQuery: String? = nil, searchResult: Bool = false, activatesPage: Bool = true, in state: AppState) async throws -> WebsiteReaderPage {
        guard let admitted = context else { throw CancellationError() }
        let selected = link
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        func current() -> Bool {
            !Task.isCancelled && !retired && context == admitted && admitted.permitsPublication(in: state) &&
                link == selected && link.base_url == selected.base_url && link.source == selected.source &&
                link.source_name == selected.source_name && link.consent_at == selected.consent_at &&
                link.consent_version == selected.consent_version
        }
        let document: WebsiteDeviceDocument?
        if selected.read_mode == .deviceDocument {
            guard member == nil, searchQuery == nil, !searchResult else { throw BasstokTransportError.invalidResponse }
            document = try await deviceBrowser?.document(url: url, baseURL: selected.base_url)
            guard current() else { throw CancellationError() }
        } else { document = nil }
        var retries = 0
        while true {
            guard current() else { throw CancellationError() }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard timeout > 0 else { throw URLError(.timedOut) }
            do {
                let page = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.readLinkedWebsite(selected, url: url, resource: resource, member: member, post: post, searchQuery: searchQuery,
                        presentation: searchResult ? .search : .page, timeout: timeout, deviceDocument: document)
                }
                guard current() else { throw CancellationError() }
                if !changingWatch { threadWatch = nil }
                if activatesPage, page.state == .ready, page.source_name == selected.source_name { currentPageURL = page.url }
                return page
            } catch let error as BasstokAPIError {
                guard current() else { throw CancellationError() }
                let delay = error.retryAfter ?? 1
                guard searchQuery == nil, error.status == 409, error.code == "update_in_progress", error.retryable, retries < 2,
                      delay.isFinite, delay > 0, delay <= 1 else { throw error }
                let pause = Duration.milliseconds(Int64((delay * 1000).rounded(.up)))
                guard ContinuousClock.now.advanced(by: pause) < deadline else { throw error }
                retries += 1
                try await Task.sleep(for: pause)
            }
        }
    }

    func canReply(to page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        !changingWatch && !retired && source == link && context?.permitsPublication(in: state) == true && link.hasVerifiedWebsiteIdentity &&
            (conversationWorkspace.map { state.canRetainWebsiteConversationReader(self, conversation: $0) } ?? true) &&
            page.replyResource != nil && page.source_name == link.source_name &&
            (replyDraft == nil || replyDraft?.destination.resource == page.resource) &&
            websiteReaderAddress(page.url, baseURL: link.base_url) == page.url
    }


    // One bounded unsent buffer within the existing navigation owner. The
    // Source bodies remain in the loaded page; quotes keep source-typed refs.
    func beginReply(to page: WebsiteReaderPage, from source: LinkedWebsite, quote: XenForoPostID? = nil, in state: AppState) -> Bool {
        if let conversation = conversationWorkspace,
           !state.admitWebsiteConversationReply(self, conversation: conversation) { return false }
        guard canReply(to: page, from: source, in: state), let resource = page.replyResource, let name = page.source_name else { return false }
        if let quote {
            guard let capability = page.reply, case .thread(let available) = capability,
                  available.quotable_posts.contains(quote), replyPhase.canEdit else { return false }
        }
        if let draft = replyDraft {
            guard draft.destination.resource == resource, draft.sourceName == name else { return false }
            replyDraft?.attachmentUpload = page.reply?.attachmentUpload
            if let quote, case .thread(let thread, _) = draft.destination, replyPhase.canEdit {
                replyDraft?.destination = .thread(thread, quote: quote); replyDraft?.url = page.url
            }
        } else {
            let destination: WebsiteReplyDestination
            switch resource {
            case .thread(let thread): destination = .thread(thread, quote: quote)
            case .conversation(let conversation): destination = .conversation(conversation)
            }
            replyDraft = .init(destination: destination, url: page.url, title: page.title, sourceName: name, attachmentUpload: page.reply?.attachmentUpload)
            replyPhase = .editing
        }
        return true
    }

    func receiveReplyAttachment(_ attachment: UploadAttachment, replacing original: UploadAttachment? = nil, draftID: UUID) -> Bool {
        guard replyPhase.canEdit, !retired, let draft = replyDraft, draft.id == draftID, let upload = draft.attachmentUpload else { return false }
        var files = draft.attachments
        if let original {
            guard let index = files.firstIndex(of: original) else { return false }
            files[index] = attachment
        } else { files.append(attachment) }
        guard upload.admits(files) else { return false }
        replyDraft?.attachments = files; replyPhase = .editing
        return true
    }
    func removeReplyAttachment(_ id: String) {
        guard replyPhase.canEdit, !retired else { return }
        replyDraft?.attachments.removeAll { $0.id == id }
    }
    func refreshReplyAttachments(on page: WebsiteReaderPage) {
        guard replyDraft?.destination.resource == page.resource else { return }
        replyDraft?.attachmentUpload = page.reply?.attachmentUpload
    }

    func editReply(_ text: String) {
        guard replyPhase.canEdit, !retired, replyDraft != nil else { return }
        guard text.utf8.count <= WebsiteReplyDraft.textLimit else { replyDraft?.editTooLong = true; return }
        replyDraft?.text = text
        replyDraft?.editTooLong = false
        replyPhase = .editing
    }

    func editPrivateReply(_ text: String, to page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) {
        guard page.kind == .privateConversation, let resource = page.replyResource, case .conversation = resource,
              replyPhase.canEdit, beginReply(to: page, from: source, in: state) else { return }
        editReply(text)
    }

    func quotePrivateReply(_ child: XenForoConversationMessageID, on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        guard replyPhase.canEdit, case .conversation(let available)? = page.reply,
              available.quotable_messages.contains(child),
              beginReply(to: page, from: source, in: state) else { return false }
        replyDraft?.destination = .conversation(available.conversation, quote: child)
        replyDraft?.url = page.url
        return true
    }

    func removeReplyQuote() {
        guard replyPhase.canEdit, let draft = replyDraft else { return }
        switch draft.destination {
        case .thread(let thread, _): replyDraft?.destination = .thread(thread, quote: nil)
        case .conversation(let conversation, _): replyDraft?.destination = .conversation(conversation, quote: nil)
        }
    }

    func clearReply() {
        replyOperation?.cancel(); replyOperation = nil
        replyDraft = nil; replyPhase = .editing
    }

    func reviewedReply(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) {
        guard case .unconfirmed = replyPhase, let draft = replyDraft, canReply(to: page, from: source, in: state),
              page.resource == draft.destination.resource, page.source_name == draft.sourceName else { return }
        // A fresh read permits a human decision only. It never confirms a send
        // by comparing bodies, authors or timestamps.
        replyPhase = .unconfirmed(reviewed: true)
    }

    func editUnconfirmedReply() {
        guard replyPhase == .unconfirmed(reviewed: true), !retired else { return }
        replyPhase = .editing
    }

    func postReply(in state: AppState) {
        guard !changingWatch, replyPhase.canEdit, replyOperation == nil, let draft = replyDraft,
              !draft.editTooLong, (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.attachments.isEmpty),
              (draft.attachments.isEmpty || draft.attachmentUpload?.admits(draft.attachments) == true),
              let admitted = context, admitted.permitsPublication(in: state), !retired,
              link.hasVerifiedWebsiteIdentity, link.source_name == draft.sourceName else { return }
        let selected = link
        replyPhase = .posting
        replyOperation = Task { [weak self] in
            let result: WebsiteReplyPhase
            do {
                switch draft.destination {
                case .thread(let thread, let quote):
                    let input = XenForoThreadReplyInput(generation: selected.generation, thread: thread, url: draft.url,
                        source_name: draft.sourceName, text: draft.text, quote: quote,
                        attachments: draft.attachments.isEmpty ? nil : draft.attachments.map(WebsiteOutgoingAttachment.init))
                    let response = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                        try await api.replyToWebsiteThread(selected, input: input)
                    }
                    switch response {
                    case .notSent(let failure): result = .notSent(failure)
                    case .unconfirmed: result = .unconfirmed(reviewed: false)
                    case .confirmed(let post, let url): result = .confirmed(.post(post), url: url)
                    }
                case .conversation(let conversation, let quote):
                    let input = XenForoConversationReplyInput(generation: selected.generation, conversation: conversation,
                        url: draft.url, source_name: draft.sourceName, text: draft.text, quote: quote,
                        attachments: draft.attachments.isEmpty ? nil : draft.attachments.map(WebsiteOutgoingAttachment.init))
                    let response = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                        try await api.replyToWebsiteConversation(selected, input: input)
                    }
                    switch response {
                    case .notSent(let failure): result = .notSent(failure)
                    case .unconfirmed: result = .unconfirmed(reviewed: false)
                    case .confirmed(let message, let url): result = .confirmed(.conversationMessage(message), url: url)
                    }
                }
            } catch {
                // A 403/500 can occur after the source committed, during cookie
                // persistence or result publication. No thrown outcome proves
                // not-sent, and cancellation cannot retract an external post.
                result = .unconfirmed(reviewed: false)
            }
            guard let self, !Task.isCancelled, !self.retired, self.context == admitted,
                  admitted.permitsPublication(in: state), self.link == selected,
                  self.replyDraft?.id == draft.id, self.replyPhase == .posting else { return }
            self.replyOperation = nil
            self.replyPhase = result
            if case .notSent(.unsupported) = result { self.replyDraft?.attachmentUpload = nil }
            if case .confirmed = result {
                self.invalidateDetail(for: draft.destination.resource)
                self.replyDraft?.text = ""; self.replyDraft?.attachments = []
            }
        }
    }

    // A hint merely offers Edit. This read obtains the actual current source
    // field; the rendered reader body is never an editable replacement.
    func beginPostEdit(_ message: WebsiteReaderMessage, on page: WebsiteReaderPage, in state: AppState) -> Bool {
        guard !retired, !changingWatch, replyPhase != .posting, context?.permitsPublication(in: state) == true,
              link.hasVerifiedWebsiteIdentity, page.verifiedSourceName == link.source_name,
              let edit = message.post_edit, page.resource == .thread(edit.thread), message.source == .post(edit.post),
              websiteReaderAddress(edit.url, baseURL: link.base_url) == edit.url,
              let sourceName = page.verifiedSourceName else { return false }
        if let existing = postEdit {
            return existing.target.thread == edit.thread && existing.target.post == edit.post
        }
        postEdit = .init(target: .init(generation: link.generation, thread: edit.thread, post: edit.post,
            url: page.url, source_name: sourceName), websiteURL: edit.url)
        readPostEdit(in: state)
        return true
    }
    func readPostEdit(in state: AppState) {
        guard let draft = postEdit, postEditOperation == nil, draft.digest.isEmpty,
              let admitted = context, !retired, admitted.permitsPublication(in: state) else { return }
        let selected = link
        postEdit?.phase = .loading
        postEditOperation = Task { [weak self] in
            let result: WebsitePostEditStatus
            do {
                result = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.readWebsitePostEdit(selected, target: draft.target)
                }
            } catch {
                if let self, self.context == admitted, self.postEdit?.id == draft.id,
                   admitted.permitsPublication(in: state),
                   (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    self.clearSourceEditing(); return
                }
                result = .notSaved(.unavailable)
            }
            guard let self, !Task.isCancelled, !self.retired, self.context == admitted,
                  admitted.permitsPublication(in: state), self.link == selected, self.postEdit?.id == draft.id else { return }
            self.postEditOperation = nil
            self.applyPostEdit(result, for: draft, saving: false)
        }
    }
    func editPostText(_ text: String) {
        guard postEdit?.phase == .editing else { return }
        guard text.utf8.count <= 16_384 else { postEdit?.editTooLong = true; return }
        postEdit?.editTooLong = false; postEdit?.text = text
    }
    func savePostEdit(in state: AppState) {
        guard let draft = postEdit, draft.phase == .editing, postEditOperation == nil,
              !draft.editTooLong, draft.text != draft.original, !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let admitted = context, !retired, admitted.permitsPublication(in: state) else { return }
        let selected = link
        postEdit?.phase = .saving
        postEditOperation = Task { [weak self] in
            let result: WebsitePostEditStatus
            do {
                result = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.saveWebsitePostEdit(selected, target: draft.target, text: draft.text, digest: draft.digest)
                }
            } catch {
                if let self, self.context == admitted, self.postEdit?.id == draft.id,
                   admitted.permitsPublication(in: state),
                   (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    self.clearSourceEditing()
                    state.notice = .init(style: .error, title: "Access changed", message: "Your changes may have been saved. Check the website before editing again.", retryable: false)
                    return
                }
                result = .unconfirmed
            }
            guard let self, !Task.isCancelled, !self.retired, self.context == admitted,
                  admitted.permitsPublication(in: state), self.link == selected, self.postEdit?.id == draft.id else { return }
            self.postEditOperation = nil
            self.applyPostEdit(result, for: draft, saving: true)
        }
    }
    private func applyPostEdit(_ result: WebsitePostEditStatus, for draft: WebsitePostEditDraft, saving: Bool) {
        switch result {
        case .editable(let text, let digest, let url) where !saving && websiteReaderAddress(url, baseURL: link.base_url) == url:
            postEdit?.original = text; postEdit?.text = text; postEdit?.digest = digest
            postEdit?.websiteURL = url; postEdit?.phase = .editing
        case .websiteOnly(let url) where websiteReaderAddress(url, baseURL: link.base_url) == url:
            postEdit?.websiteURL = url; postEdit?.phase = .websiteOnly
        case .notSaved(let failure): postEdit?.phase = .notSaved(failure)
        case .saved(let post, let url) where saving && post == draft.target.post && websiteReaderAddress(url, baseURL: link.base_url) == url:
            invalidateDetail(for: .thread(draft.target.thread)); postEdit?.phase = .saved(url)
        case .unconfirmed where saving: postEdit?.phase = .unconfirmed
        default: postEdit?.phase = saving ? .unconfirmed : .notSaved(.unavailable)
        }
    }
    func clearPostEdit() { postEditOperation?.cancel(); postEditOperation = nil; postEdit = nil }

    func watchAvailability(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> XenForoThreadWatchAvailability? {
        guard !retired, source == link, context?.permitsPublication(in: state) == true, link.hasVerifiedWebsiteIdentity,
              page.source_name == link.source_name, websiteReaderAddress(page.url, baseURL: link.base_url) == page.url,
              let watch = page.thread_watch, page.resource == .thread(watch.thread) else { return nil }
        if case .finished(let thread, .confirmed(_, let value, _))? = threadWatch, thread == watch.thread {
            return .init(thread: thread, state: value)
        }
        return watch
    }
    func performWatch(_ input: XenForoThreadWatchInput, in state: AppState) {
        if case .finished(_, .unconfirmed)? = threadWatch { return }
        guard !retired, !changingWatch, replyPhase != .posting, let admitted = context, admitted.permitsPublication(in: state),
              link.hasVerifiedWebsiteIdentity, input.generation == link.generation, input.source_name == link.source_name,
              validXenForoID(input.thread.value), websiteReaderAddress(input.url, baseURL: link.base_url) == input.url else { return }
        let selected = link
        threadWatch = .changing(input.thread)
        watchOperation = Task { [weak self] in
            let result: WebsiteThreadWatchStatus
            do {
                result = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.setWebsiteThreadWatch(selected, input: input)
                }
            } catch { result = .unconfirmed }
            guard let self, !Task.isCancelled, !self.retired, self.context == admitted, admitted.permitsPublication(in: state),
                  self.link == selected, self.link.base_url == selected.base_url, self.link.source == selected.source,
                  self.link.source_name == selected.source_name, self.link.consent_at == selected.consent_at,
                  self.link.consent_version == selected.consent_version, self.threadWatch == .changing(input.thread) else { return }
            self.watchOperation = nil
            self.threadWatch = .finished(input.thread, result)
            if case .confirmed(_, let value, _) = result {
                for index in self.savedPages.indices where self.savedPages[index].page.resource == .thread(input.thread) {
                    self.savedPages[index].page.thread_watch = .init(thread: input.thread, state: value)
                }
            }
        }
    }
    func clearWatch() { watchOperation?.cancel(); watchOperation = nil; threadWatch = nil }
    isolated deinit { postEditOperation?.cancel(); replyOperation?.cancel(); watchOperation?.cancel(); attachmentOperation?.cancel(); removeAttachmentFile() }

    // The existing reader
    // owns this one disposable file and operation, never a canonical Asset.
    func openAttachment(_ attachment: WebsiteAttachment, on page: WebsiteReaderPage, in state: AppState) {
        guard let admitted = context, !retired, admitted.permitsPublication(in: state), page.state == .ready,
              attachment.isListed(on: page) else { return }
        if case .conversationMessage = attachment, !link.hasVerifiedWebsiteIdentity || page.verifiedSourceName != link.source_name { return }
        let selected = link
        clearAttachment()
        attachmentPreview = .loading(attachment, pageURL: page.url)
        attachmentOperation = Task { [weak self] in
            guard let self else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && !self.retired && self.context == admitted && admitted.permitsPublication(in: state) && self.link == selected &&
                    self.attachmentPreview?.attachment == attachment && self.attachmentPreview?.pageURL == page.url
            }
            do {
                let payload = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.readWebsiteAttachment(selected, pageURL: page.url, attachment: attachment)
                }
                guard current() else { return }
                let file = try payload.writeTemporaryFile(named: attachment.name)
                guard current() else { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()); return }
                self.attachmentPreview = .ready(attachment, pageURL: page.url, fileURL: file)
            } catch {
                guard current() else { return }
                self.attachmentPreview = .unavailable(attachment, pageURL: page.url)
            }
        }
    }
    private func removeAttachmentFile() {
        if let file = attachmentPreview?.fileURL { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }
    func clearAttachment() {
        attachmentOperation?.cancel(); attachmentOperation = nil
        removeAttachmentFile(); attachmentPreview = nil
    }
    func clearAttachment(ifFile file: URL) {
        guard attachmentPreview?.fileURL == file else { return }
        clearAttachment()
    }
    func attachmentFile(on page: WebsiteReaderPage?, admittedUnder admitted: WebsiteReaderContext?, in state: AppState) -> URL? {
        guard !retired, let admitted, context == admitted, admitted.permitsPublication(in: state),
              let page, let preview = attachmentPreview, preview.pageURL == page.url, preview.attachment.isListed(on: page)
        else { return nil }
        return preview.fileURL
    }
}


private struct WebsiteReplyComposer: View {
    @Environment(AppState.self) private var state
    @Bindable var owner: WebsiteReaderOwner
    let link: LinkedWebsite
    let page: WebsiteReaderPage
    let busy: Bool
    let quotePreview: WebsiteReaderMessage?
    @Binding var writing: Bool
    let close: () -> Void
    let checkDiscussion: (String) -> Void
    let posted: (WebsiteMessageIdentity, String) -> Void
    @State private var attachmentSelection = WebsiteAttachmentSelection()
    @State private var discard = false
    @State private var editAgain = false

    private var draft: WebsiteReplyDraft? {
        guard !owner.retired, owner.link == link, owner.context?.permitsPublication(in: state) == true,
              let draft = owner.replyDraft, case .thread = draft.destination,
              draft.destination.resource == page.resource else { return nil }
        return draft
    }
    private var canReply: Bool { !busy && owner.canReply(to: page, from: link, in: state) }
    private var canPost: Bool {
        canReply && owner.replyPhase.canEdit && !attachmentSelection.busy && draft?.editTooLong != true &&
            (draft?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || draft?.attachments.isEmpty == false) &&
            (draft?.attachments.isEmpty != false || draft?.attachmentUpload?.admits(draft?.attachments ?? []) == true)
    }

    var body: some View {
        Group {
            if let draft {
                VStack(alignment: .leading, spacing: 4) {
                    if case .thread(_, let quote?) = draft.destination {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                if let preview = quotePreview, preview.source == .post(quote) {
                                    Text(preview.author_name).font(.caption).foregroundStyle(.secondary)
                                    Text(memberMarkdown(preview.body, baseURL: URL(string: link.base_url)))
                                        .font(.subheadline).lineLimit(2)
                                } else { Text(localized("Quoted post")).font(.subheadline) }
                            }
                            Spacer(minLength: 0)
                            Button(localized("Remove quote"), systemImage: "xmark.circle.fill") { owner.removeReplyQuote() }
                                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                                .disabled(!owner.replyPhase.canEdit || busy)
                                .accessibilityIdentifier("website-reply-quote-remove")
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .accessibilityElement(children: .contain).accessibilityIdentifier("website-reply-quote")
                    }
                    Text(localized("From: {0}", draft.sourceName)).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).accessibilityIdentifier("website-reply-identity")
                    WebsiteAttachmentDraftRows(attachments: draft.attachments, selection: attachmentSelection,
                        editable: owner.replyPhase.canEdit && !busy, isCurrent: { attachmentCurrent(draft.id) },
                        remove: owner.removeReplyAttachment)
                        .padding(.horizontal, 16)
                    recovery.padding(.horizontal, 16).font(.footnote)
                    MessageComposerLayout(expanded: writing) {
                        HStack(spacing: 0) {
                            if let upload = draft.attachmentUpload {
                                WebsiteAttachmentMenu(selection: attachmentSelection,
                                    enabled: canReply && owner.replyPhase.canEdit && draft.attachments.count < upload.maximum_count)
                            }
                            Menu {
                                Button(localized("Keep draft"), systemImage: "keyboard.chevron.compact.down") { writing = false; close() }
                                    .accessibilityIdentifier("website-reply-cancel")
                                Button(localized("Discard reply"), role: .destructive) { discard = true }
                                    .accessibilityIdentifier("website-reply-discard")
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.system(size: 22)).frame(width: 44, height: 44)
                            }
                            .disabled(owner.replyPhase == .posting || attachmentSelection.busy)
                            .accessibilityLabel(localized("Reply options")).accessibilityIdentifier("website-reply-options")
                        }
                        // The accepted native inline input edits only this
                        // reader's exact draft; there is no Chat send owner.
                        ChatTextInput(text: Binding(get: { self.draft?.text ?? "" }, set: {
                            guard canReply else { return }
                            owner.editReply($0)
                        }), focused: $writing, editingContext: nil,
                            editable: canReply && owner.replyPhase.canEdit, send: postReply)
                            .padding(.horizontal, 12)
                        HStack(spacing: 0) {
                            Button { _ = postReply() } label: {
                                Group {
                                    if owner.replyPhase == .posting { ProgressView() }
                                    else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
                                }.frame(width: 44, height: 44)
                            }
                            .disabled(!canPost)
                            .accessibilityLabel(localized("Send to {0}, {1}, as {2}", link.name, page.title, draft.sourceName))
                            .accessibilityIdentifier("website-reply-post")
                        }
                    }
                    .padding(6)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    if !draft.attachments.isEmpty, draft.attachmentUpload == nil {
                        Text(localized("Attachments are no longer available in this reply form. Your selected files are still here."))
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                    }
                    if draft.editTooLong {
                        Text(localized("Your change exceeds the 16 KB reply limit. Your previous text was kept."))
                            .font(.footnote).foregroundStyle(.red).padding(.horizontal, 16).accessibilityIdentifier("website-reply-limit")
                    }
                }
                .background(.bar)
                .modifier(WebsiteAttachmentSelectionModifier(selection: attachmentSelection, identity: draft.id,
                    isCurrent: { attachmentCurrent(draft.id) }, receive: { file, original in
                        owner.receiveReplyAttachment(file, replacing: original, draftID: draft.id)
                    }))
                .toolbar(.hidden, for: .tabBar)
            }
        }
        .onChange(of: owner.replyPhase) {
            if draft != nil, case .confirmed(let post, let url) = owner.replyPhase { writing = false; posted(post, url) }
        }
        .onAppear {
            if draft != nil, case .confirmed(let post, let url) = owner.replyPhase { writing = false; posted(post, url) }
        }
        .confirmationDialog(localized("Discard this reply?"), isPresented: $discard, titleVisibility: .visible) {
            Button(localized("Discard reply"), role: .destructive) { owner.clearReply(); writing = false; close() }
        } message: { Text(localized("This removes your unsent text here. It cannot remove anything already posted on the website.")) }
        .alert(localized("Post a new reply?"), isPresented: $editAgain) {
            Button(localized("Cancel"), role: .cancel) {}
            Button(localized("Edit reply")) { owner.editUnconfirmedReply(); writing = true }
        } message: { Text(localized("The earlier reply may already be posted. Continue only after checking.")) }
    }

    @ViewBuilder private var recovery: some View {
        switch owner.replyPhase {
        case .notSent(let failure):
            Text(localized(failure == .source_rejected ? "The website did not accept this reply. Your text is still here." :
                failure == .unsupported ? "This website’s reply form is not supported. Your text is still here." :
                "The reply could not be sent. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-reply-not-sent")
        case .unconfirmed(let reviewed):
            VStack(alignment: .leading, spacing: 8) {
                Text(localized("Posting couldn’t be confirmed. Your reply may already be on the website. Check before posting again."))
                    .foregroundStyle(.secondary).accessibilityIdentifier("website-reply-unconfirmed")
                Button(localized("Check post")) { writing = false; checkDiscussion(draft?.url ?? page.url) }
                    .disabled(busy).accessibilityIdentifier("website-reply-check")
                if reviewed {
                    Button(localized("Edit as a new reply")) { editAgain = true }
                        .disabled(busy).accessibilityIdentifier("website-reply-edit-again")
                }
            }
        default: EmptyView()
        }
    }

    private func postReply() -> Bool {
        guard canPost else { return false }
        writing = false
        owner.postReply(in: state)
        // External acceptance alone cannot clear the native text input.
        return false
    }

    private func attachmentCurrent(_ id: UUID) -> Bool {
        canReply && owner.replyPhase.canEdit && draft?.id == id
    }
}

struct WebsiteReaderRoute: Hashable, Sendable {
    let address: String
    let resource: XenForoResource?
    let member: XenForoMemberID?
    let post: XenForoPostID?

    init(address: String, resource: XenForoResource? = nil, member: XenForoMemberID? = nil, post: XenForoPostID? = nil) {
        self.address = address
        self.resource = resource
        self.member = member
        self.post = post
    }

    func continuing(to address: String, parent: XenForoResource? = nil) -> Self {
        Self(address: address, resource: resource ?? parent, member: member, post: address == self.address ? post : nil)
    }

    func admitting(_ page: WebsiteReaderPage) throws -> Self {
        guard page.state != .ready || ((resource == nil || page.resource == resource) && (member == nil || page.member_profile?.member == member) &&
            (post == nil || page.kind == .discussion && page.messages.contains(where: { $0.source == .post(post!) }))) else {
            throw BasstokTransportError.invalidResponse
        }
        // An authentication redirect or failed read cannot retarget the
        // original destination or erase its already established identity.
        return page.state == .ready
            ? Self(address: page.url, resource: resource ?? page.resource, member: member ?? page.member_profile?.member, post: post) : self
    }
}

// A source conversation stays in its original workspace. It is not a Chat,
// and only its closed server-derived sender relation establishes direction.
@MainActor private struct WebsitePrivateConversationView: View {
    @Environment(AppState.self) private var state
    @Bindable var owner: WebsiteReaderOwner
    let link: LinkedWebsite
    let page: WebsiteReaderPage
    let authorImages: [WebsiteMessageIdentity: CGImage]
    let busy: Bool
    let restoredMessage: XenForoConversationMessageID?
    @Binding var visibleMessage: String?
    let read: (String) -> Void
    let openMember: (XenForoMemberTarget) -> Void
    let posted: (XenForoConversationMessageID, String) -> Void
    @State private var attachmentSelection = WebsiteAttachmentSelection()
    @State private var attachmentIdentity = UUID()
    @State private var writing = false
    @State private var discard = false
    @State private var editAgain = false
    @State private var position = ScrollPosition(idType: String.self)

    private var draft: WebsiteReplyDraft? {
        guard owner.context?.permitsPublication(in: state) == true, !owner.retired, owner.link == link,
              let draft = owner.replyDraft, draft.destination.resource == page.resource else { return nil }
        return draft
    }
    private var canReply: Bool { !busy && owner.canReply(to: page, from: link, in: state) }
    private var canPost: Bool {
        canReply && owner.replyPhase.canEdit && draft?.editTooLong != true &&
            !attachmentSelection.busy &&
            (draft?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || draft?.attachments.isEmpty == false) &&
            (draft?.attachments.isEmpty != false || draft?.attachmentUpload?.admits(draft?.attachments ?? []) == true)
    }

    private func captionReference(_ message: WebsiteReaderMessage) -> String? {
        guard let reference = message.author_reference, !reference.isEmpty, reference.utf8.count <= 32,
              reference.first != "0", reference.utf8.allSatisfy({ (48...57).contains($0) }),
              !message.author_name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return reference
    }

    private var groupedAuthorMessages: Set<WebsiteMessageIdentity> {
        var names: [String: String] = [:]
        var ambiguous: Set<String> = []
        for message in page.messages {
            guard let reference = captionReference(message) else { continue }
            if let name = names[reference], name != message.author_name { ambiguous.insert(reference) }
            names[reference] = message.author_name
        }
        var grouped: Set<WebsiteMessageIdentity> = []
        for (previous, message) in zip(page.messages, page.messages.dropFirst()) {
            guard let reference = captionReference(message), reference == captionReference(previous),
                  message.author_name == previous.author_name, message.sender == previous.sender,
                  !ambiguous.contains(reference) else { continue }
            grouped.insert(message.source)
        }
        return grouped
    }

    var body: some View {
        let grouped = groupedAuthorMessages
        let continued = Set(zip(page.messages, page.messages.dropFirst()).compactMap { previous, next in
            grouped.contains(next.source) ? previous.source : nil
        })
        let selectedDraftID = draft?.id ?? attachmentIdentity
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 7) {
                if let previous = page.previous {
                    Button(localized("Earlier")) { writing = false; read(previous) }
                        .disabled(busy).frame(maxWidth: .infinity)
                        .accessibilityIdentifier("website-page-previous")
                }
                ForEach(page.messages) { message in
                    MessageBubbleRow(isOutgoing: message.sender == .viewer) {
                        AvatarView(name: message.author_name, identity: link.id + ":" + (message.author_reference ?? message.author_name),
                            size: 28, image: authorImages[message.source],
                            fallback: message.author_reference.map(validXenForoID) == true ? .illustrated : .initials)
                            .opacity(continued.contains(message.source) ? 0 : 1)
                            .accessibilityIdentifier("website-message-avatar-" + message.id)
                    } content: {
                        VStack(alignment: message.sender == .viewer ? .trailing : .leading, spacing: 4) {
                            // This source-local display hint only compacts captions on
                            // this page; it never establishes ownership or direction.
                            if message.sender != .viewer && !grouped.contains(message.source) {
                                MessageSenderCaption {
                                    if let member = message.author_member {
                                        Button(message.author_name) { openMember(member) }.buttonStyle(.plain)
                                    } else { Text(message.author_name) }
                                }
                                .accessibilityIdentifier("website-message-author-" + message.id)
                            }
                            MessageBubbleBody(isOutgoing: message.sender == .viewer) {
                                Text(memberMarkdown(bubbleBody(message.body), baseURL: URL(string: link.base_url)))
                            }
                            .accessibilityIdentifier("website-message-" + message.id)
                            .accessibilityValue(Text(message.sender == .viewer ? localized("You") + " · " + message.author_name : message.author_name))
                            .contextMenu {
                                if let member = message.author_member {
                                    Button(localized("View member"), systemImage: "person.crop.circle") { openMember(member) }
                                }
                                Button(localized("Copy"), systemImage: "doc.on.doc") {
                                    guard !owner.retired, owner.link == link, owner.context?.permitsPublication(in: state) == true else { return }
                                    UIPasteboard.general.string = message.body
                                }
                                if canReply, case .conversation(let available)? = page.reply,
                                   case .conversationMessage(let child) = message.source,
                                   available.quotable_messages.contains(child), owner.replyPhase.canEdit {
                                    Button(localized("Reply"), systemImage: "arrowshape.turn.up.left") {
                                        if owner.quotePrivateReply(child, on: page, from: link, in: state) { writing = true }
                                    }
                                }
                            }
                            WebsiteAttachmentRows(owner: owner, link: link, page: page, attachments: message.attachments)
                            if let date = message.created_at?.basstokDate {
                                Text(date.basstokRelativeText).font(.caption2).foregroundStyle(.secondary)
                            }
                            if let reactions = message.reactions { Text(reactions).font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array(message.links.enumerated()), id: \.offset) { _, reference in
                                if let url = URL(string: reference.url) { Link(localized("Open link on website"), destination: url) }
                            }
                        }
                    }
                    .id(message.id)
                }
                if let next = page.next {
                    Button(localized("Later")) { writing = false; read(next) }
                        .disabled(busy).frame(maxWidth: .infinity)
                        .accessibilityIdentifier("website-page-next")
                }
                recovery.id("private-reply-recovery")
                if !page.warnings.isEmpty {
                    Text(localized("Some media or links aren’t shown. Open the website for the complete page."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .scrollTargetLayout()
        }
        .background(Color(uiColor: .systemBackground))
        .defaultScrollAnchor(.bottom)
        // Overflowing history keeps its bottom behavior; short history starts at the top.
        .defaultScrollAnchor(.top, for: .alignment)
        .scrollPosition($position, anchor: .top)
        .onChange(of: position.viewID(type: String.self)) { _, current in
            // Visibility is a progress hint; it must not replace a restore command.
            if let current, page.messageForReadPosition(current) == current { visibleMessage = current }
        }
        .onChange(of: restoredMessage, initial: true) { restorePosition() }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: writing) {
            if writing, let last = page.messages.last { position.scrollTo(id: last.id, anchor: .bottom) }
        }
        .onChange(of: owner.replyPhase) {
            switch owner.replyPhase {
            case .confirmed(.conversationMessage(let message), let url):
                if draft != nil { posted(message, url) }
            case .notSent, .unconfirmed:
                writing = false
                position.scrollTo(id: "private-reply-recovery", anchor: .bottom)
            default: break
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .modifier(WebsiteAttachmentSelectionModifier(selection: attachmentSelection, identity: selectedDraftID,
            isCurrent: { attachmentCurrent && owner.replyDraft?.id == selectedDraftID }, receive: { file, original in
                owner.receiveReplyAttachment(file, replacing: original, draftID: selectedDraftID)
            }))
        .modifier(MediaEditingWorkspace())
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            if owner.replyDraft == nil { _ = owner.beginReply(to: page, from: link, in: state) }
            if draft != nil, case .confirmed(.conversationMessage(let message), let url) = owner.replyPhase { posted(message, url) }
        }
        .confirmationDialog(localized("Discard this reply?"), isPresented: $discard, titleVisibility: .visible) {
            Button(localized("Discard reply"), role: .destructive) { owner.clearReply(); _ = owner.beginReply(to: page, from: link, in: state); writing = false }
        } message: { Text(localized("This removes your unsent text here. It cannot remove anything already posted on the website.")) }
        .alert(localized("Post a new reply?"), isPresented: $editAgain) {
            Button(localized("Cancel"), role: .cancel) {}
            Button(localized("Edit reply")) { owner.editUnconfirmedReply(); writing = true }
        } message: { Text(localized("The earlier reply may already be posted. Continue only after checking.")) }
    }

    private func bubbleBody(_ body: String) -> String {
        // Source wrapper/paragraph boundaries may add empty outer lines. Keep
        // every internal line and indentation while giving the bubble its own padding.
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.drop(while: { $0.allSatisfy(\.isWhitespace) }).reversed()
            .drop(while: { $0.allSatisfy(\.isWhitespace) }).reversed().joined(separator: "\n")
    }

    private func restorePosition() {
        guard let restoredMessage, !owner.retired, owner.link == link,
              owner.context?.permitsPublication(in: state) == true,
              page.messages.contains(where: { $0.source == .conversationMessage(restoredMessage) }) else { return }
        position.scrollTo(id: restoredMessage.value, anchor: .top)
    }

    @ViewBuilder private var recovery: some View {
        switch owner.replyPhase {
        case .notSent(let failure):
            Text(localized(failure == .source_rejected ? "The website did not accept this reply. Your text is still here." :
                failure == .unsupported ? "This website’s reply form is not supported. Your text is still here." :
                "The reply could not be sent. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-reply-not-sent")
        case .unconfirmed(let reviewed):
            VStack(alignment: .leading, spacing: 8) {
                Text(localized("Posting couldn’t be confirmed. Your reply may already be on the website. Check before posting again."))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("website-reply-unconfirmed")
                Button(localized("Check direct messages")) { read(draft?.url ?? page.url) }
                    .disabled(busy).accessibilityIdentifier("website-reply-check")
                if reviewed {
                    Button(localized("Edit as a new reply")) { editAgain = true }
                        .disabled(busy).accessibilityIdentifier("website-reply-edit-again")
                }
            }
        default: EmptyView()
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let draft, case .conversation(_, let child?) = draft.destination {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let quoted = page.messages.first(where: { $0.source == .conversationMessage(child) }) {
                            Text(quoted.author_name).font(.caption).foregroundStyle(.secondary)
                            Text(bubbleBody(quoted.body)).font(.subheadline).lineLimit(2)
                        } else { Text(localized("Quoted message")).font(.subheadline) }
                    }
                    Spacer(minLength: 0)
                    Button(localized("Remove quote"), systemImage: "xmark.circle.fill") { owner.removeReplyQuote() }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        .disabled(!owner.replyPhase.canEdit).accessibilityIdentifier("website-private-quote-remove")
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("website-private-quote")
            }
            if let name = page.verifiedSourceName, writing || draft != nil {
                Text(localized("From: {0}", name)).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).accessibilityIdentifier("website-reply-identity")
            }
            if let draft {
                WebsiteAttachmentDraftRows(attachments: draft.attachments, selection: attachmentSelection,
                    editable: owner.replyPhase.canEdit, isCurrent: { attachmentCurrent }, remove: owner.removeReplyAttachment)
                    .padding(.horizontal, 16)
            }
            MessageComposerBar(expanded: writing) {
                if let upload = draft?.attachmentUpload {
                    WebsiteAttachmentMenu(selection: attachmentSelection,
                        enabled: canReply && owner.replyPhase.canEdit && (draft?.attachments.count ?? 0) < upload.maximum_count)
                } else if draft != nil {
                    Menu {
                        Button(localized("Keep draft"), systemImage: "keyboard.chevron.compact.down") { writing = false }
                            .accessibilityIdentifier("website-reply-cancel")
                        Button(localized("Discard reply"), role: .destructive) { discard = true }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.system(size: 22))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(localized("Reply options"))
                    .disabled(owner.replyPhase == .posting).accessibilityIdentifier("website-reply-options")
                } else {
                    Color.clear.frame(width: 0, height: 44).accessibilityHidden(true)
                }

                // The same native input as Chat, without a fabricated Chat
                // editing context, attachment owner or canonical send path.
                ChatTextInput(text: Binding(get: { draft?.text ?? "" }, set: {
                    guard !busy else { return }
                    owner.editPrivateReply($0, to: page, from: link, in: state)
                }), focused: $writing, editingContext: nil,
                    editable: canReply && owner.replyPhase.canEdit, send: postReply)
                    .padding(.horizontal, 12)

                HStack(spacing: 0) {
                    Button { _ = postReply() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                            .frame(width: 44, height: 44)
                    }
                    .disabled(!canPost)
                    .accessibilityLabel(localized("Post to {0}, {1}, as {2}", link.name, page.title, page.verifiedSourceName ?? ""))
                    .accessibilityIdentifier("website-reply-post")
                }
            }
            if draft?.editTooLong == true {
                Text(localized("Your change exceeds the 16 KB reply limit. Your previous text was kept."))
                    .font(.footnote).foregroundStyle(.red).accessibilityIdentifier("website-reply-limit")
            }
            if owner.replyPhase == .posting {
                HStack { ProgressView(); Text(localized("Posting… Closing cannot retract a post that has started.")) }
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .background(.bar)
    }

    private func postReply() -> Bool {
        guard canPost else { return false }
        owner.postReply(in: state)
        // Native Chat clears on local acceptance. External submission keeps its
        // unsent text until an exact source result is confirmed by this owner.
        return false
    }
    private var attachmentCurrent: Bool {
        !busy && !owner.retired && owner.link == link && owner.context?.permitsPublication(in: state) == true &&
            owner.replyPhase.canEdit && owner.replyDraft?.destination.resource == page.resource
    }

}

// The same compact Thread heading serves Today and the source's own lists.
struct WebsiteThreadHeading: View {
    let title: String
    let excerpt: String?
    var body: some View {
        NewsStoryHeading(title: title, excerpt: excerpt, newsWeight: false)
            .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
    }
}

// Keep UIKit's own Back control, gesture and transition. The source's long
// entrance name must not become the next resource's Back-button title.
private struct WebsiteBackButtonDisplay: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.bind() }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.unbind() }

    final class Controller: UIViewController {
        private weak var item: UINavigationItem?
        private var previous = UINavigationItem.BackButtonDisplayMode.default
        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            bind()
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            bind()
        }
        func bind() {
            var candidate = parent
            while let owner = candidate {
                if owner.navigationController?.viewControllers.contains(where: { $0 === owner }) == true {
                    if item !== owner.navigationItem {
                        unbind()
                        item = owner.navigationItem
                        previous = owner.navigationItem.backButtonDisplayMode
                    }
                    owner.navigationItem.backButtonDisplayMode = .minimal
                    return
                }
                candidate = owner.parent
            }
        }
        func unbind() {
            if item?.backButtonDisplayMode == .minimal { item?.backButtonDisplayMode = previous }
            item = nil
        }
    }
}

// When New posts is empty,
// continue through the supplied Topics, rather than ending at five highlights.
// These are disposable source-page cursors, never a global chronological index.
struct WebsiteChannelTopics: Sendable {
    private struct Cursor: Sendable {
        var url: String
        var children: [String]?
        var next: String?
        var previous: String?
    }
    private var paths: [[Cursor]]
    private var branch = 0
    private(set) var revision = 0

    init(root: WebsiteReaderPage) {
        paths = root.entries.filter { $0.presentation?.isForum == true }.map { [Cursor(url: $0.url)] }
    }

    var next: String? { paths.isEmpty ? nil : paths[branch].last?.url }

    // Fairly rotate active forum pages and directory enumeration. The frontier
    // is bounded by one source page; deeper children keep their parent cursor
    // instead of dropping remaining forums or imposing a lifetime history cap.
    mutating func receive(_ page: WebsiteReaderPage) throws {
        guard !paths.isEmpty,
              page.state == .ready, [.category, .forum].contains(page.kind) else {
            throw BasstokTransportError.invalidResponse
        }
        let children = page.entries.filter { $0.presentation?.isForum == true }.map(\.url)
        let retainedBytes = paths.flatMap { $0 }.reduce(0) { total, cursor in
            total + cursor.url.utf8.count + (cursor.next?.utf8.count ?? 0) +
                (cursor.children ?? []).reduce(0) { $0 + $1.utf8.count }
        }
        guard retainedBytes + children.reduce(0, { $0 + $1.utf8.count }) <= 2 * 1024 * 1024 else {
            throw BasstokTransportError.invalidResponse
        }
        paths[branch][paths[branch].count - 1].children = children
        paths[branch][paths[branch].count - 1].next = page.next
        // Consume already parsed directory controls locally. A parent is read
        // once, rather than again for every child. Only the next unread source
        // page is returned to the existing reader's network operation.
        while !paths.isEmpty, var current = paths[branch].last, current.children != nil {
            while let child = current.children?.first,
                  paths[branch].contains(where: { $0.url == child }) { current.children?.removeFirst() }
            if let child = current.children?.first {
                current.children?.removeFirst()
                paths[branch][paths[branch].count - 1] = current
                if paths.count < 200 { paths.append([Cursor(url: child)]) }
                else {
                    guard paths[branch].count < 64 else { throw BasstokTransportError.invalidResponse }
                    paths[branch].append(Cursor(url: child))
                }
            } else if let next = current.next, next != current.url, next != current.previous,
                      !paths[branch].contains(where: { $0.url == next }) {
                paths[branch][paths[branch].count - 1] = Cursor(url: next, previous: current.url)
            } else {
                paths[branch].removeLast()
            }
            if paths[branch].isEmpty { paths.remove(at: branch) }
            else { branch += 1 }
            if !paths.isEmpty { branch %= paths.count }
        }
        revision += 1
    }
}

struct LinkedWebsiteReaderView: View {
    // Navigation metadata only. Retry re-enters the same current owner/session read fence.
    private struct ConversationReadFailure {
        let conversation: XenForoConversationID
        let url: String
        let title: String
    }
    private enum ReaderFailure {
        case message(String)
        case conversation(ConversationReadFailure)

        var text: String {
            switch self {
            case .message(let text): text
            case .conversation: localized("Couldn’t read these direct messages. Try again.")
            }
        }
    }

    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State var link: LinkedWebsite
    let initialURL: String
    let initialMessage: XenForoConversationMessageID?
    let admittedScope: PersonalPresentation.Scope
    var startInManagement = false
    var close: (() -> Void)? = nil
    @State private var page: WebsiteReaderPage?
    @State private var pageReadAt = Date()
    @State private var busy = false
    @State private var failure: ReaderFailure?
    @State private var consent = false
    @State private var login: WebsiteLoginAttempt?
    @State private var currentURL = ""
    @State private var visibleMessage: String?
    @State private var disconnectConfirmation = false
    @State private var context: WebsiteReaderContext?
    @State private var operation: Task<Void, Never>?
    @State private var managing = false
    @State private var owner: WebsiteReaderOwner
    @State private var resumeRoute: WebsiteReaderRoute
    @State private var didStart = false
    @State private var destination: WebsiteReaderRoute?
    @State private var suspendedPosition: (url: String, message: String)?
    @State private var showsDiscussionCreation = false
    @State private var showsConversationCreation = false
    @State private var showsSettings = false
    @State private var showsSearch = false
    @State private var selectedSearch: XenForoSearch?
    @State private var searchQuery = ""
    @State private var searchSubmission = 0
    @State private var searchDestination: WebsiteReaderRoute?
    @State private var searchTitle = ""
    @State private var showsReply = false
    @State private var showsPostEdit = false
    @State private var replyWriting = false
    @State private var watchConfirmation: WebsiteThreadWatchConfirmation?
    // Native presentation belongs to this current reader, not every ancestor
    // observing the shared download owner in the NavigationStack.
    @State private var presentedAttachment: URL?
    private var authorImages: [WebsiteMessageIdentity: CGImage] { page.map { owner.authorImages(on: $0) } ?? [:] }
    @State private var imageReadIdentity = UUID()
    @State private var attemptedActivityContinuation: String?
    @State private var channelTopics: WebsiteChannelTopics?
    @State private var activityBottomVisible = false
    @State private var visibleImageRows: Set<String> = []
    @State private var attemptedPreviewRows: [String: Date] = [:]

    let admittedEntry: ((WebsiteReaderContext) -> Void)?
    let retainOwner: ((WebsiteReaderOwner) -> Void)?

    init(link: LinkedWebsite, initialURL: String, admittedScope: PersonalPresentation.Scope,
         startInManagement: Bool = false, close: (() -> Void)? = nil, owner: WebsiteReaderOwner? = nil,
         expectedResource: XenForoResource? = nil, expectedMember: XenForoMemberID? = nil, initialMessage: XenForoConversationMessageID? = nil, expectedPost: XenForoPostID? = nil,
         admittedEntry: ((WebsiteReaderContext) -> Void)? = nil,
         retainOwner: ((WebsiteReaderOwner) -> Void)? = nil) {
        _link = State(initialValue: link)
        self.initialURL = initialURL
        self.initialMessage = initialMessage
        self.admittedEntry = admittedEntry
        self.retainOwner = retainOwner
        self.admittedScope = admittedScope
        self.startInManagement = startInManagement
        self.close = close
        _owner = State(initialValue: owner ?? WebsiteReaderOwner(link: link))
        _context = State(initialValue: owner?.context)
        let route = WebsiteReaderRoute(address: initialURL, resource: expectedResource, member: expectedMember, post: expectedPost)
        _visibleMessage = State(initialValue: expectedPost?.value)
        let saved = owner?.savedPage(initialURL)?.page
        _page = State(initialValue: saved.flatMap { (try? route.admitting($0)) == nil ? nil : $0 })
        _channelTopics = State(initialValue: owner?.savedPage(initialURL)?.channelTopics)
        _managing = State(initialValue: startInManagement)
        _resumeRoute = State(initialValue: route)
    }

    private var readerContent: some View {
        Group {
            if showsSearch, let search = selectedSearch {
                XenForoSearchView(owner: owner, link: link, search: search, admittedScope: admittedScope,
                    query: $searchQuery, destination: $searchDestination, submission: searchSubmission)
            } else if showsRootIndex {
                rootIndex
            } else if context?.permitsPublication(in: state) != true {
                ProgressView().accessibilityLabel(localized("Loading")).accessibilityIdentifier("website-loading")
            } else if managing, login == nil {
                communitySettings
            } else if let page, page.state == .ready, let profile = page.member_profile {
                memberProfile(profile, on: page)
            } else if resumeRoute.member != nil, login == nil, let page, page.state == .unsupported || page.state == .unavailable {
                ContentUnavailableView(localized("Member unavailable"), systemImage: "person.crop.circle",
                    description: Text(localized("This profile isn’t available from the website.")))
            } else if let page, page.state == .ready, !managing, page.kind == .search || page.kind == .alerts {
                XenForoDiscoveryList(page: page, open: openDiscovery, more: { url in navigatePage(url, on: page) })
            } else if let page, page.state == .ready, !managing,
                      [XenForoPageKind.forumIndex, .category, .forum, .conversationIndex, .recentActivity].contains(page.kind), page.messages.isEmpty {
                if page.kind == .conversationIndex {
                    List { indexRows(page) }.listStyle(.insetGrouped)
                } else {
                    List {
                        forumContext(page)
                        indexRows(page)
                    }.listStyle(.plain)
                        .background(Color(uiColor: .systemBackground))
                }
            } else if let page, page.state == .ready, page.kind == .privateConversation, !managing {
                if !owner.retired, owner.context == context, owner.link == link {
                    WebsitePrivateConversationView(owner: owner, link: link, page: page, authorImages: authorImages, busy: busy,
                        restoredMessage: restoredPrivateMessage(on: page),
                        visibleMessage: $visibleMessage,
                        read: { url in refreshPrivateConversation(page, at: url) }, openMember: openMember,
                        posted: { message, url in
                            owner.clearReply()
                            suspendedPosition = (url, message.value)
                            refreshPrivateConversation(page, at: url)
                        })
                        .task(id: visibleMessage) { await savePosition() }
                        .quickLookPreview($presentedAttachment)
                } else { ProgressView() }
            } else if let page, page.state == .ready, !managing {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let opening = openingPost(on: page)
                        let replies = page.messages.filter { message in
                            guard let opening else { return true }
                            return message.source != opening.source
                        }
                        let noReplies = opening != nil && replies.isEmpty && page.previous == nil && page.next == nil
                        if let title = page.emptyIndexTitle {
                            ContentUnavailableView(localized(title), systemImage: "text.bubble")
                                .accessibilityIdentifier("website-empty-index")
                        }
                        if let opening {
                            openingArticle(opening, on: page).id(opening.id)
                            Divider().padding(.top, 20)
                        }
                        if page.kind == .discussion {
                            Text(localized(noReplies ? "No replies yet" : "Replies"))
                                .font(noReplies ? .headline : .title2.bold())
                                .accessibilityAddTraits(.isHeader).padding()
                        }
                        if let previous = page.previous {
                            Button(localized("Earlier")) { run { await load(previous, continuing: page.resource) } }
                                .accessibilityIdentifier("website-page-previous")
                        }
                        ForEach(replies) { message in
                            CommunityCommentRow(name: message.author_name, date: message.created_at?.basstokDate,
                                                openProfile: message.author_member.map { member in { openMember(member) } },
                                                profileIdentifier: "website-member-" + message.id,
                                                reply: replyAction(for: message, on: page),
                                                replyEnabled: !busy,
                                                replyIdentifier: quoteIdentifier(message),
                                                replyAccessibilityLabel: localized("Reply")) {
                                postAvatar(message)
                            } content: {
                                postBody(message, on: page)
                            } actions: {
                                postActions(message, on: page)
                            } footer: {
                                EmptyView()
                            }
                            .id(message.id)
                            Divider().padding(.horizontal)
                        }
                        if let next = page.next {
                            Button(localized("Later")) { run { await load(next, continuing: page.resource) } }
                                .accessibilityIdentifier("website-page-next")
                        }
                        // Related topics belong after the comments. Global source
                        // navigation stays in the landing page and information menu.
                        if page.entries.contains(where: { if case .thread = $0.resource { true } else { false } }) {
                            VStack(alignment: .leading, spacing: 16) {
                                let similar = page.entries.filter { if case .thread = $0.resource { true } else { false } }
                                if !similar.isEmpty {
                                    Text(localized("Related posts")).font(.headline)
                                        .accessibilityIdentifier("website-similar-topics")
                                    ForEach(Array(similar.enumerated()), id: \.offset) { _, entry in entryRow(entry) }
                                }
                            }.font(.subheadline).padding()
                        }
                        if !page.warnings.isEmpty {
                            Text(localized("Some media or links aren’t shown. Open the website for the complete page."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .scrollTargetLayout()
                    .readableColumn()
                }
                .scrollPosition(id: $visibleMessage, anchor: .top)
                .scrollDismissesKeyboard(.interactively)
                .task(id: visibleMessage) { await savePosition() }
                .quickLookPreview($presentedAttachment)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsReply, page.kind == .discussion, owner.replyDraft?.destination.resource == page.resource {
                        WebsiteReplyComposer(owner: owner, link: link, page: page, busy: busy, quotePreview: replyPreview,
                            writing: $replyWriting, close: { showsReply = false; replyWriting = false },
                            checkDiscussion: { url in run { await load(url, continuing: page.resource) } },
                            posted: { post, url in
                                showsReply = false; replyWriting = false
                                owner.clearReply()
                                suspendedPosition = (url, post.value)
                                run { await load(url, continuing: page.resource) }
                            })
                    }
                }
                .modifier(MediaEditingWorkspace())
            } else if let login {
                WebsiteNativeSignInView(entry: .website(login), startWithBrowser: login.browserConsent != .signedInSession, cancelled: {
                    self.login = nil
                    run { await reconcileLogin() }
                }, selectedDiscussion: { selected, target in
                    guard login.context.permitsPublication(in: state), context == login.context,
                          owner.replace(selected, under: login.context) else { return }
                    link = selected
                    state.websiteConnectionChanged(selected)
                    self.login = nil
                    managing = startInManagement
                    if target == resumeRoute.address { run { await load(target) } }
                    else { destination = WebsiteReaderRoute(address: target) }
                }, deviceFinished: { selected, browser in
                    guard login.context.permitsPublication(in: state), context == login.context,
                          owner.replace(selected, under: login.context) else { return }
                    owner.deviceBrowser = browser
                    link = selected; self.login = nil; managing = startInManagement
                    state.websiteConnectionChanged(selected)
                    run { await load(resumeRoute.address, explicitlyRequested: true) }
                }) { selected, value in
                    guard login.context.permitsPublication(in: state), context == login.context,
                          owner.replace(selected, under: login.context) else { return }
                    link = selected
                    state.websiteConnectionChanged(selected)
                    guard let accepted = try? resumeRoute.admitting(value) else {
                        self.login = nil
                        managing = startInManagement
                        run { await load(resumeRoute.address) }
                        return
                    }
                    let replacement = owner.reusingPreviews(on: value)
                    page = replacement.page; attemptedPreviewRows = replacement.attempts
                    pageReadAt = Date()
                    imageReadIdentity = UUID()
                    currentURL = accepted.address
                    resumeRoute = accepted
                    self.login = nil
                    managing = startInManagement
                }
                .id(login.id)
            } else if busy {
                ProgressView().accessibilityLabel(localized("Loading")).accessibilityIdentifier("website-loading")
            } else if case .conversation(let failed)? = failure, privateConversationTitle != nil {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Direct messages unavailable"), systemImage: "text.bubble")
                } description: {
                    Text(localized("Couldn’t read these direct messages. Try again."))
                } actions: {
                    Button(localized("Retry")) { run { await load(failed.url, refreshingConversation: failed.conversation) } }
                        .accessibilityIdentifier("website-private-read-retry")
                }
                .toolbar(.hidden, for: .tabBar)
            } else {
                Form {
                    Section {
                        Text(link.name).font(.headline)
                        Text(accessStatus).foregroundStyle(.secondary)
                            .accessibilityIdentifier("website-access-status")
                        Text(URL(string: link.base_url)?.host ?? link.base_url).foregroundStyle(.secondary)
                    }
                    Section {
                        Button(localized(link.read_mode == .deviceDocument ? "Continue on website" : "Sign in")) { consent = true }
                            .accessibilityIdentifier("website-native-sign-in")
                    } footer: {
                        Text(localized(link.read_mode == .deviceDocument ? "Open this website on this device to continue reading privately in Basstok." : "Sign in with your website username and password. Basstok verifies the session before showing you as signed in."))
                    }
                    if let failure {
                        Section { Text(failure.text).foregroundStyle(.secondary) }
                    } else if page?.state == .needsInteraction {
                        Section {
                            Text(localized(link.read_mode == .deviceDocument ? "Complete the website’s check in the browser, then tap Done." : "The website requires a security check. Basstok cannot bypass it; some websites may not allow server access."))
                        }
                    }
                }
            }
        }
    }

    private func openingArticle(_ message: WebsiteReaderMessage, on page: WebsiteReaderPage) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            NewsArticleHeader(sourceName: owner.identityPage?.community?.name ?? link.name,
                title: page.title, sourceIdentifier: "website-article-source", titleIdentifier: "website-article-title") {
                if let member = message.author_member {
                    Button { openMember(member) } label: { articleByline(message) }
                        .buttonStyle(.plain).accessibilityIdentifier("website-member-" + message.id)
                } else { articleByline(message) }
                if let date = message.created_at?.basstokDate {
                    Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                }
            }
            postBody(message, on: page, article: true)
            HStack(spacing: 16) {
                if let reply = replyAction(for: message, on: page) {
                    Button(action: reply) {
                        Text(localized("Reply")).font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy).accessibilityIdentifier(quoteIdentifier(message))
                }
            }
        }
        .padding(.horizontal).padding(.top, 10)
    }

    private func articleByline(_ message: WebsiteReaderMessage) -> some View {
        HStack(spacing: 8) {
            postAvatar(message, size: 24)
            Text(localized("By {0}", message.author_name)).font(.subheadline)
        }
    }

    private func postAvatar(_ message: WebsiteReaderMessage, size: CGFloat = 36) -> some View {
        AvatarView(name: message.author_name, identity: link.id + ":" + (message.author_reference ?? message.author_name),
            size: size, image: authorImages[message.source],
            fallback: message.author_reference.map(validXenForoID) == true ? .illustrated : .initials)
            .accessibilityIdentifier("website-message-avatar-" + message.id)
    }

    @ViewBuilder private func postBody(_ message: WebsiteReaderMessage, on page: WebsiteReaderPage, article: Bool = false) -> some View {
        if article { WebsiteAttachmentRows(owner: owner, link: link, page: page, attachments: message.attachments) }
        CommunityPostBody(text: memberMarkdown(message.body, baseURL: URL(string: link.base_url)))
            .accessibilityIdentifier("website-message-" + message.id)
        if !article { WebsiteAttachmentRows(owner: owner, link: link, page: page, attachments: message.attachments) }
        ForEach(Array(message.links.enumerated()), id: \.offset) { _, reference in
            if let url = URL(string: reference.url) { Link(localized("Open link on website"), destination: url) }
        }
    }

    @ViewBuilder private func postActions(_ message: WebsiteReaderMessage, on page: WebsiteReaderPage, article: Bool = false) -> some View {
        if case .thread(let thread) = page.resource, case .post(let post) = message.source,
           let reactions = message.post_reaction {
            WebsitePostReactionControl(link: link, thread: thread, post: post, url: page.url,
                available: reactions, enabled: !busy && !owner.changingWatch && owner.replyPhase != .posting &&
                    page.source_name == link.source_name && link.hasVerifiedWebsiteIdentity,
                readIdentity: imageReadIdentity,
                refresh: { run { await load(page.url, continuing: page.resource) } }) {
                    if article { readerActionItems(page).disabled(busy) }
                    postActionItems(message, on: page).disabled(busy)
                }
                .id(message.source)
        } else if message.post_edit != nil || message.report != nil || (article && hasInfoActions) {
            Menu {
                if article { readerActionItems(page).disabled(busy) }
                postActionItems(message, on: page).disabled(busy)
            } label: {
                MoreActionsLabel()
            }
            .accessibilityLabel(localized("More"))
            .accessibilityIdentifier(article ? "website-options" : (message.report == nil ? "website-post-actions-" : "website-report-") + message.id)
        }
    }

    @ViewBuilder private func postActionItems(_ message: WebsiteReaderMessage, on page: WebsiteReaderPage) -> some View {
        if message.post_edit != nil {
            Button("Edit", systemImage: "pencil") {
                showsPostEdit = owner.beginPostEdit(message, on: page, in: state)
            }.accessibilityIdentifier("website-edit-post-" + message.id)
        }
        if let report = message.report, let url = URL(string: report.url) {
            Link(destination: url) {
                SwiftUI.Label(localized("Report on Website"), systemImage: "exclamationmark.bubble")
            }
        }
    }

    private func openMember(_ member: XenForoMemberTarget) {
        guard context?.permitsPublication(in: state) == true, owner.context == context, !owner.retired,
              page?.messages.contains(where: { $0.author_member == member }) == true,
              websiteReaderAddress(member.url, baseURL: link.base_url) == member.url else { return }
        destination = WebsiteReaderRoute(address: member.url, member: member.member)
    }

    private func memberProfile(_ profile: XenForoMemberProfile, on page: WebsiteReaderPage) -> some View {
        Form {
            ContactCardIdentity(name: profile.name, identifier: "website-member-profile", subtitle: profile.title) {
                AvatarView(name: profile.name, identity: link.id + ":" + profile.member.value, size: 144,
                    image: owner.image(.member(profile.member), on: page), fallback: .illustrated)
                    .accessibilityLabel(localized("Profile image"))
            } actions: { EmptyView() }
            if !profile.fields.isEmpty {
                Section {
                    ForEach(Array(profile.fields.enumerated()), id: \.offset) { _, field in
                        LabeledContent(field.label, value: field.value)
                    }
                }
            }
        }.accessibilityIdentifier("website-member-profile")
    }

    private var communitySettings: some View {
        let identity = page?.community != nil ? page : owner.identityPage
        return Form {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    AvatarView(name: link.name, identity: link.id, size: 72, shape: .roundedSquare,
                        image: identity.flatMap { owner.image(.community, on: $0) }, imageContentMode: .fit)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(identity?.community?.name ?? link.name).font(.title2.bold())
                        if let description = identity?.community?.description {
                            Text(description).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }.padding(.vertical, 8)
            }.accessibilityIdentifier("website-settings-identity")
            if let identity, let name = identity.verifiedSourceName {
                Section {
                    CommunitySignedInRow(name: name) {
                        AvatarView(name: name, identity: link.id + ":" + (identity.viewer?.user_id ?? name),
                            size: 44, image: owner.image(.viewer, on: identity),
                            fallback: (identity.viewer?.user_id).map(validXenForoID) == true ? .illustrated : .initials)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("website-source-identity")
                }
            }
            Section {
                HStack(spacing: 12) {
                    Image("XenForoMark").resizable().scaledToFit().saturation(0).opacity(0.7)
                        .frame(width: 24, height: 24).accessibilityLabel("XenForo")
                    Text(URL(string: link.base_url)?.host ?? link.base_url)
                }.foregroundStyle(.secondary).accessibilityIdentifier("website-settings-address")
                if page?.verifiedSourceName == nil {
                    Text(accessStatus).foregroundStyle(.secondary).accessibilityIdentifier("website-access-status")
                }
            }
            Section {
                Button(localized(link.read_mode == .deviceDocument ? "Continue on website" : link.hasVerifiedWebsiteIdentity ? "Sign in again" : "Sign in")) { consent = true }
                    .accessibilityIdentifier("website-native-sign-in")
            }
            Section {
                Button(localized(removalAction), role: .destructive) { disconnectConfirmation = true }
                    .disabled(busy).accessibilityIdentifier("website-disconnect")
            } footer: {
                Text(localized("Disconnect removes this website and its saved login from Basstok. Your website account is kept."))
            }
        }.accessibilityIdentifier("website-settings")
    }

    private var readerNavigation: some View {
        readerContent.frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { if !showsSearch { await load(resumeRoute.address, explicitlyRequested: true) } }
        .safeAreaInset(edge: .top, spacing: 0) {
            if page?.state == .ready, let failure {
                HStack {
                    Text(failure.text).font(.footnote)
                    Spacer()
                    Button(localized("Retry")) { run { await load(resumeRoute.address, explicitlyRequested: true) } }
                }.padding().background(.bar)
            }
        }
        .task(id: optionalReadIdentity) {
            guard !Task.isCancelled, !optionalReadIdentity.isEmpty else { return }
            if !managing { await loadPagePreviews() }
            await loadImages(.identity)
            await loadImages(.page)
        }
        .task(id: indexImageReadIdentity) {
            // Only private-index portraits follow visibility. Scrolling cannot
            // cancel or reorder the public page's excerpt batches.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, !indexImageReadIdentity.isEmpty else { return }
            await loadImages(.privateIndex)
        }
        .sheet(isPresented: $showsPostEdit) {
            WebsitePostTextEditor(owner: owner) { address, post in
                showsPostEdit = false
                owner.clearPostEdit()
                run {
                    await load(address, continuing: .thread(post.thread), explicitlyRequested: true)
                    visibleMessage = post.post.value
                }
            }
        }
        .navigationDestination(item: $destination) { route in
            LinkedWebsiteReaderView(link: owner.link, initialURL: route.address,
                admittedScope: admittedScope, close: close, owner: routedReader(route.resource), expectedResource: route.resource, expectedMember: route.member, expectedPost: route.post,
                retainOwner: state.retainWebsiteReader)
        }
        .navigationBarBackButtonHidden(login != nil)
        .onChange(of: owner.retired) { if owner.retired { closeSearch(refreshesPage: false); showsReply = false; replyWriting = false; showsDiscussionCreation = false; showsConversationCreation = false; watchConfirmation = nil } }
        .onChange(of: owner.replyDraft?.id) { if owner.replyDraft == nil { showsReply = false; replyWriting = false } }
        .onChange(of: owner.attachmentPreview?.fileURL) {
            guard destination == nil, !showsDiscussionCreation, !showsConversationCreation, !managing else { presentedAttachment = nil; return }
            presentedAttachment = owner.attachmentFile(on: page, admittedUnder: context, in: state)
        }
        .onChange(of: presentedAttachment) { previous, current in
            if current == nil, let previous { owner.clearAttachment(ifFile: previous) }
        }
        .toolbar {
            let articleURL = showsArticle ? page.flatMap { URL(string: $0.url) } : nil
            if let articleURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: articleURL) {
                        SwiftUI.Label(localized("Share"), systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("website-share-post")
                }
            }
            if !showsSearch, !showsDiscussionCreation, !showsConversationCreation, login == nil, let title = privateConversationTitle {
                ToolbarItem(placement: .principal) {
                    Text(title).font(.headline).lineLimit(1)
                        .accessibilityIdentifier("website-private-destination")
                }
            }
            if !showsSearch, !showsDiscussionCreation, !showsConversationCreation, login == nil, !managing, let page,
               owner.canCreateConversation(on: page, from: link, in: state) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized(owner.conversationCreation == nil || owner.conversationCreation?.retired == true ? "New message" : "Continue message"), systemImage: "square.and.pencil") {
                        if owner.beginConversationCreation(on: page, from: link, in: state) { showsConversationCreation = true }
                    }.labelStyle(.iconOnly).accessibilityIdentifier("website-new-message")
                }
            }
            if !showsSearch, !showsDiscussionCreation, !showsConversationCreation, login == nil, !managing, let page,
               owner.canCreateDiscussion(on: page, from: link, in: state) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized(owner.discussionCreation == nil || owner.discussionCreation?.retired == true ? "New post" : "Continue post"), systemImage: "square.and.pencil") {
                        if owner.beginDiscussionCreation(on: page, from: link, in: state) { showsDiscussionCreation = true }
                    }.labelStyle(.iconOnly).accessibilityIdentifier("website-new-discussion")
                }
            }
            if !showsSearch, !showsDiscussionCreation, !showsConversationCreation, login == nil, let close {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Done"), action: close)
                        .accessibilityIdentifier("linked-website-entry-done")
                }
            }
            if !showsSearch, !showsDiscussionCreation, !showsConversationCreation, login == nil, !managing,
               let page, page.state == .ready {
                if showsRootIndex {
                    if !page.entries.isEmpty {
                        ToolbarItem(placement: .topBarLeading) {
                            Menu(localized("Topics")) {
                                ForEach(Array(page.entries.enumerated()), id: \.offset) { _, entry in
                                    if showsIndexEntry(entry, on: page), let target = websiteReaderAddress(entry.url, baseURL: link.base_url) {
                                        NavigationLink {
                                            LinkedWebsiteReaderView(link: owner.link, initialURL: target,
                                                admittedScope: admittedScope, close: close, owner: owner, expectedResource: entry.resource)
                                        } label: { Text(entry.label) }
                                        .accessibilityIdentifier(entryIdentifier(entry))
                                    }
                                }
                            }.accessibilityIdentifier("website-topics")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            if let url = URL(string: page.url) {
                                ShareLink(item: url) { SwiftUI.Label(localized("Share Channel"), systemImage: "square.and.arrow.up") }
                            }
                            Button(localized("Information"), systemImage: "info.circle") { showsSettings = true }
                                .accessibilityIdentifier("website-information")
                        } label: { MoreActionsLabel() }
                        .accessibilityIdentifier("website-options")
                    }
                } else if showsArticle, let opening = openingPost(on: page) {
                    if #available(iOS 26.0, *), articleURL != nil,
                       opening.post_reaction != nil || opening.post_edit != nil || opening.report != nil || hasInfoActions {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        postActions(opening, on: page, article: true)
                    }
                } else if hasInfoActions {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            readerActionItems(page).disabled(busy)
                        } label: { MoreActionsLabel() }
                        .accessibilityIdentifier("website-options")
                    }
                }
            }
        }
    }

    @ViewBuilder private func readerActionItems(_ page: WebsiteReaderPage) -> some View {
        if page.previous != nil || page.next != nil {
            Section {
                if let previous = page.previous {
                    Button(localized("Earlier page")) { navigatePage(previous, on: page) }
                        .accessibilityIdentifier("website-menu-page-previous")
                }
                if let next = page.next {
                    Button(localized("Later page")) { navigatePage(next, on: page) }
                        .accessibilityIdentifier("website-menu-page-next")
                }
            }
        }
        if let watch = owner.watchAvailability(on: page, from: link, in: state) {
            Section {
                if owner.changingWatch {
                    Text(localized("Updating…"))
                } else if case .finished(let thread, .unconfirmed)? = owner.threadWatch, thread == watch.thread {
                    Text(localized("Follow change couldn’t be confirmed."))
                    Button(localized("Check post")) { run { await load(page.url) } }
                        .accessibilityIdentifier("website-watch-check")
                } else {
                    let action: XenForoThreadWatchAction = watch.state == .watching ? .unwatch : .watchWithoutEmail
                    Button(localized(watch.state == .watching ? "Unfollow post" : "Follow post"), systemImage: watch.state == .watching ? "minus.circle" : "plus.circle") {
                        guard let name = page.verifiedSourceName else { return }
                        watchConfirmation = .init(input: .init(generation: link.generation, thread: watch.thread,
                            url: page.url, source_name: name, action: action), community: link.name, title: page.title)
                    }.accessibilityIdentifier("website-thread-watch")
                    if case .finished(let thread, .notChanged(_))? = owner.threadWatch, thread == watch.thread {
                        Text(localized("Following was not changed."))
                    }
                }
            }
        }
    }

    private func openingPost(on page: WebsiteReaderPage) -> WebsiteReaderMessage? {
        page.first_post.flatMap { first in page.messages.first { $0.source == .post(first) } }
    }


    // Following's identity read can supply the
    // root's Search control before arrival. It is not a complete feed page.
    private var retainedRootIdentity: WebsiteReaderPage? {
        guard resumeRoute.address == link.base_url, resumeRoute.resource == nil,
              resumeRoute.member == nil, resumeRoute.post == nil,
              admittedScope == state.personalPresentationScope, !owner.retired, owner.link == link,
              owner.context == context, context?.permitsPublication(in: state) == true,
              let identity = owner.identityPage, identity.state == .ready, identity.url == link.base_url,
              identity.source_name == link.source_name else { return nil }
        return identity
    }

    private var readerSearch: XenForoSearch? {
        guard !owner.retired, owner.link == link, owner.context == context,
              context?.permitsPublication(in: state) == true else { return nil }
        // A completed read, including absent capability or access loss, wins.
        if let page { return owner.availableSearch(on: page) }
        return retainedRootIdentity.flatMap { owner.availableSearch(on: $0) }
    }

    private var showsRootIndex: Bool {
        guard !managing, login == nil, resumeRoute.address == link.base_url,
              resumeRoute.resource == nil, resumeRoute.member == nil, resumeRoute.post == nil else { return false }
        return page == nil ? failure == nil : isIndex && page?.messages.isEmpty == true
    }

    private var rootIndex: some View {
        // Keep the native List and its scroll edge mounted through the actual
        // root read. Identity supplies only known chrome; loading is not empty.
        List {
            if context?.permitsPublication(in: state) == true, owner.context == context,
               owner.link == link, !owner.retired, let page, page.state == .ready {
                overviewActivity(page)
                if page.next != nil || channelTopics?.next != nil {
                    Group {
                        if let failure {
                            Button(localized("Try again")) {
                                self.failure = nil
                                attemptedActivityContinuation = nil
                                if let next = page.next { run { await loadActivityContinuation(next) } }
                                else { run { await loadTopicContinuation() } }
                            }.accessibilityLabel(failure.text + " " + localized("Try again"))
                        } else {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                        }
                    }
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("website-channel-continuation")
                    .onScrollVisibilityChange(threshold: 0.1) { activityBottomVisible = $0 }
                }
                if page.recent_activity.isEmpty, page.forum_highlights.isEmpty {
                    Section(localized("Topics")) { indexRows(page) }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityLabel(localized("Loading")).accessibilityIdentifier("website-loading")
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .background(Color(uiColor: .systemBackground))
        .refreshable { await load(resumeRoute.address, explicitlyRequested: true) }
        .background(NativeSearchListContainment(enabled: true).frame(width: 0, height: 0))
        .task(id: "\(activityBottomVisible):\(busy):\(channelTopics?.revision ?? -1):\(page?.next ?? "")") {
            guard activityBottomVisible, !busy, failure == nil else { return }
            if let next = page?.next { run { await loadActivityContinuation(next) } }
            else if channelTopics?.next != nil { run { await loadTopicContinuation() } }
        }
    }

    // A single native field
    // drives the source's own search/results task, retaining its exact routes.
    @ViewBuilder private var readerSearchContent: some View {
        if !managing, login == nil, !showsDiscussionCreation, !showsConversationCreation,
           !owner.retired, selectedSearch != nil || readerSearch != nil {
            readerNavigation
                .background(NativeSearchListContainment(enabled: isIndex && !showsRootIndex).frame(width: 0, height: 0))
                .pullDownSearch(text: $searchQuery, isPresented: Binding(
                    get: { showsSearch && searchDestination == nil },
                    set: { presented in
                        if presented {
                            guard !showsSearch, let search = readerSearch,
                                  owner.context == context, context?.permitsPublication(in: state) == true else { return }
                            searchTitle = readerTitle
                            selectedSearch = search
                            showsSearch = true
                        } else if showsSearch, searchDestination == nil {
                            closeSearch()
                        }
                    }), onSubmit: { searchSubmission &+= 1 })
        } else {
            readerNavigation
        }
    }

    private func closeSearch(refreshesPage: Bool = true) {
        showsSearch = false; selectedSearch = nil; searchQuery = ""
        searchSubmission = 0; searchDestination = nil; searchTitle = ""
        if refreshesPage {
            context = owner.context
            run { await load(resumeRoute.address) }
        }
    }

    var body: some View {
        if LinkedWebsiteAvailability.enabled { reader }
    }

    private var reader: some View {
        readerSearchContent
        .navigationTitle(readerTitle)
        .navigationBarTitleDisplayMode(resumeRoute.address == link.base_url && !managing ? .large : .inline)
        .background(WebsiteBackButtonDisplay().frame(width: 0, height: 0))
        // Authorization renewal can remove the root's optional Search chrome.
        // Information and its active sign-in task retain this stable host.
        .sheet(isPresented: $showsSettings, onDismiss: {
            guard let admitted = owner.admit(in: state, scope: admittedScope) else { return }
            context = admitted; link = owner.link
            run { await load(resumeRoute.address) }
        }) {
            NavigationStack {
                LinkedWebsiteReaderView(link: owner.link, initialURL: link.base_url, admittedScope: admittedScope,
                    startInManagement: true, close: { showsSettings = false }, owner: owner)
            }
        }
        .navigationDestination(isPresented: $showsConversationCreation) {
            if let creation = owner.conversationCreation {
                WebsiteConversationCreationView(owner: creation,
                    checkIndex: { url in resumeRoute = WebsiteReaderRoute(address: url) }, sent: { conversation, url in
                        creation.retire(); owner.conversationCreation = nil
                        resumeRoute = WebsiteReaderRoute(address: url, resource: .conversation(conversation))
                    })
            }
        }
        .navigationDestination(isPresented: $showsDiscussionCreation) {
            if let creation = owner.discussionCreation {
                WebsiteDiscussionCreationView(owner: creation, checkForum: { url in resumeRoute = resumeRoute.continuing(to: url) }, posted: { thread, url in
                    creation.retire(); owner.discussionCreation = nil
                    resumeRoute = WebsiteReaderRoute(address: url, resource: .thread(thread))
                })
            }
        }
        .task(id: state.selectedTab) {
            // A retained TabView destination need not appear again on return.
            // Re-admit its visible reader after tab suspension, not ancestors
            // covered by a child destination or an editing workspace.
            guard destination == nil, !showsSearch, !showsSettings, !showsDiscussionCreation, !showsConversationCreation,
                  context == nil || context?.tab == state.selectedTab else { return }
            if let previous = owner.context, previous.tab != state.selectedTab {
                owner.enter(under: WebsiteReaderContext(state: state), in: state)
            }
            guard let admitted = owner.admit(in: state, scope: admittedScope) else {
                // An inactive tab keeps its stack, but cannot publish or start
                // source work. Only lost scope/access dismisses this reader.
                guard owner.context?.permitsRetention(in: state) != true else { return }
                owner.retire()
                suspendedPosition = nil; invalidate(); dismiss(); return
            }
            context = admitted
            link = owner.link
            admittedEntry?(admitted)
            retainOwner?(owner)
            if !didStart { managing = startInManagement; didStart = true }
            await load(resumeRoute.address)
            if let page, page.kind == .discussion, owner.replyDraft?.destination.resource == page.resource {
                showsReply = true
            }
        }
        .onDisappear {
            watchConfirmation = nil
            showsReply = false; replyWriting = false
            if let context, !context.permitsRetention(in: state) {
                owner.retire()
                suspendedPosition = nil
            } else if let page, let visibleMessage, page.messageForReadPosition(visibleMessage) != nil {
                suspendedPosition = (page.url, visibleMessage)
            }
            invalidate(preservingList: true)
        }
        .onChange(of: owner.sourcePresentationIdentity) { if page?.state == .ready { invalidate() } }
        .onChange(of: state.presentationPublicationFence()) {
            if owner.context?.permitsRetention(in: state) != true { owner.retire(); suspendedPosition = nil; invalidate(); dismiss() }
        }
        .onChange(of: state.selectedTab) {
            if state.selectedTab != owner.context?.tab { closeSearch(refreshesPage: false); owner.leaveReadingStack(); invalidate() }
        }
        // Optional creation discovery must not hold up the ordinary private index.
        // SwiftUI cancels this exact-page inspection on navigation or retirement.
        .task(id: imageReadIdentity) {
            guard !Task.isCancelled, !busy, let admitted = context, admitted.permitsPublication(in: state),
                  owner.context == admitted, owner.link == link, !owner.retired else { return }
            guard let current = page, current.state == .ready, owner.isCurrent(current), current.kind == .conversationIndex,
                  current.source_name == link.source_name, link.hasVerifiedWebsiteIdentity else { return }
            if let checked = owner.conversationCreationCheckedAt, Date().timeIntervalSince(checked) < 300 {
                owner.conversationCreation?.reviewed(on: current, in: state)
                return
            }
            let selected = link
            do {
                let available = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.inspectWebsiteConversationCreation(selected,
                        input: .init(generation: selected.generation, url: current.url, source_name: selected.source_name ?? ""))
                }
                guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), page?.url == current.url,
                      owner.context == admitted, owner.link == selected, link == selected, !owner.retired else { return }
                owner.availableConversationCreation = available
                owner.conversationCreationCheckedAt = Date()
                rememberPage()
                owner.conversationCreation?.reviewed(on: current, in: state)
            } catch {
                guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), page?.url == current.url,
                      owner.context == admitted, owner.link == selected, !owner.retired else { return }
                if let error = error as? BasstokAPIError, [401, 403, 404].contains(error.status) {
                    owner.clearSourceEditing(); page = nil
                }
            }
        }
        .onChange(of: state.personalPresentationScope) { owner.retire(); suspendedPosition = nil; invalidate(); dismiss() }
        .confirmationDialog(localized(watchConfirmation?.input.action == .unwatch ? "Unfollow this post?" : "Follow this post?"), isPresented: Binding(
            get: { watchConfirmation != nil }, set: { if !$0 { watchConfirmation = nil } }),
            titleVisibility: .visible, presenting: watchConfirmation) { pending in
            Button(localized(pending.input.action.label)) { owner.performWatch(pending.input, in: state) }
        } message: { pending in
            Text(pending.community + "\n" + pending.title + "\n" + localized("As: ") + pending.input.source_name)
        }
        .confirmationDialog(localized(removalAction == "Disconnect" ? "Disconnect this website?" : "Remove this website?"), isPresented: $disconnectConfirmation, titleVisibility: .visible) {
            Button(localized(removalAction), role: .destructive) { run { await disconnect() } }
        } message: {
            Text(localized("This removes its saved link and login session from Basstok. It does not delete your website account."))
        }
        .confirmationDialog(localized(link.read_mode == .deviceDocument ? "Share website pages with Basstok?" : "Allow server access to this website?"), isPresented: $consent, titleVisibility: .visible) {
            Button(localized(link.read_mode == .deviceDocument || link.consent_version == "website-server-browser-access-1" ? "Continue on website" : "Continue to sign-in")) { run { await beginLogin() } }
        } message: {
            Text(localized(link.read_mode == .deviceDocument ? WebsiteNativeSignInView.deviceConsentMessage : link.consent_version == "website-server-browser-access-1"
                ? WebsiteNativeSignInView.browserConsentMessage : WebsiteNativeSignInView.consentMessage))
        }
    }

    private var isIndex: Bool {
        guard !managing, login == nil, let page, page.state == .ready else { return false }
        return [.forumIndex, .category, .forum, .conversationIndex, .recentActivity].contains(page.kind)
    }

    @ViewBuilder private func overviewActivity(_ page: WebsiteReaderPage) -> some View {
        let rows = page.recent_activity.isEmpty ? page.forum_highlights : page.recent_activity
        if !rows.isEmpty {
            // The original News channel is one continuous feed. A Section
            // per story adds Settings-group spacing between ordinary headlines.
            Section {
                ForEach(rows, id: \.url) { entry in
                    entryRow(entry, story: true)
                }
            }
        }
    }

    private func sourceLogo(_ image: CGImage, maximumWidth: CGFloat, maximumHeight: CGFloat) -> some View {
        let ratio = CGFloat(image.width) / CGFloat(max(1, image.height))
        let width = min(maximumWidth, maximumHeight * ratio)
        return Image(decorative: image, scale: 1).resizable().scaledToFit()
            .frame(width: width, height: width / ratio).accessibilityHidden(true)
    }

    @ViewBuilder private func forumContext(_ page: WebsiteReaderPage) -> some View {
        let forumImage = owner.image(.forum, on: page)
        if forumImage != nil || page.forum?.description != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let forumImage { sourceLogo(forumImage, maximumWidth: 160, maximumHeight: 52) }
                if let description = page.forum?.description {
                    Text(description).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("website-forum-about")
                }
            }.padding(.vertical, 8).listRowSeparator(.hidden)
        }
    }

    @ViewBuilder private func indexRows(_ page: WebsiteReaderPage) -> some View {
        if page.kind == .conversationIndex,
           !page.entries.contains(where: { showsIndexEntry($0, on: page) }) {
            ContentUnavailableView(localized("No direct messages"), systemImage: "text.bubble")
                .accessibilityIdentifier("website-empty-index")
        } else if let title = page.emptyIndexTitle {
            ContentUnavailableView(localized(title), systemImage: "text.bubble")
                .accessibilityIdentifier("website-empty-index")
        }
        if let previous = page.previous {
            Button(localized("Earlier")) { run { await load(previous, continuing: page.resource) } }
                .accessibilityIdentifier("website-page-previous")
        }
        ForEach(Array(page.entries.enumerated()), id: \.offset) { _, entry in
            if showsIndexEntry(entry, on: page) {
                entryRow(entry)
            }
        }
        if let next = page.next {
            Button(localized("Later")) { run { await load(next, continuing: page.resource) } }
                .accessibilityIdentifier("website-page-next")
        }
        if !page.warnings.isEmpty {
            Text(localized("Some media or links aren’t shown. Open the website for the complete page."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func routedReader(_ resource: XenForoResource?) -> WebsiteReaderOwner {
        if case .conversation(let conversation)? = resource {
            return state.retainedWebsiteConversationReader(link: owner.link,
                context: WebsiteReaderContext(state: state), conversation: conversation)
        }
        return owner
    }

    private func showsIndexEntry(_ entry: WebsiteReaderReference, on page: WebsiteReaderPage) -> Bool {
        guard let target = websiteReaderAddress(entry.url, baseURL: link.base_url) else { return false }
        // News owns stories and source navigation. Conversations enter through
        // Messages or exact typed deep links, never a duplicate News control.
        if target == page.direct_messages?.url { return false }
        if state.selectedTab == .communities, case .conversation? = entry.resource { return false }
        return entry.resource != nil || (target != page.url && target != link.base_url)
    }

    @ViewBuilder private func entryRow(_ entry: WebsiteReaderReference, story: Bool = false) -> some View {
        let latest: XenForoConversationPresentation? = if case .conversation(let details)? = entry.presentation { details } else { nil }
        let isStory: Bool = if case .thread? = entry.resource { true } else { story }
        if let target = websiteReaderAddress(latest?.latest_url ?? entry.url, baseURL: link.base_url) {
            NavigationLink {
                LinkedWebsiteReaderView(link: owner.link, initialURL: target, admittedScope: admittedScope,
                    close: close, owner: routedReader(entry.resource), expectedResource: entry.resource, initialMessage: latest?.latest_message,
                    retainOwner: state.retainWebsiteReader)
            } label: {
                if isStory {
                    WebsiteThreadHeading(title: entry.label, excerpt: entry.presentation?.preview)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    CommunityDiscoveryRow(title: entry.label, preview: entry.presentation?.preview,
                        previewLineLimit: entry.presentation?.isForum == true ? nil : 3, showsDisclosure: !isIndex) {
                        if let presentation = entry.presentation {
                            if presentation.isForum {
                                AvatarView(name: entry.label, identity: link.id + ":" + entry.url, size: 44,
                                    shape: .roundedSquare, fallback: .forum)
                            } else if let author = presentation.author {
                                AvatarView(name: author, identity: link.id + ":" + (presentation.authorReference ?? author), size: 36,
                                    image: page.flatMap { owner.image(.indexEntry(entry.url), on: $0) }, fallback: presentation.authorReference == nil ? .initials : .illustrated)
                            }
                        }
                    } metadata: {
                        if case .conversation(let details)? = entry.presentation, !details.participants.isEmpty {
                            Text(details.participants.map(\.name).joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
                .navigationLinkIndicatorVisibility(isStory ? .hidden : .automatic)
                .listRowInsets(isStory ? EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16) : nil)
                .listRowBackground(isStory ? Color.clear : nil)
                .alignmentGuide(.listRowSeparatorLeading) { isStory ? 0 : $0[.listRowSeparatorLeading] }
                .alignmentGuide(.listRowSeparatorTrailing) { isStory ? $0.width : $0[.listRowSeparatorTrailing] }
                .foregroundStyle(.primary).accessibilityIdentifier(entryIdentifier(entry))
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    guard case .conversation? = entry.resource else { return }
                    if visible { visibleImageRows.insert(entry.url) }
                    else { visibleImageRows.remove(entry.url) }
                }
        }
    }

    private func replyAction(for message: WebsiteReaderMessage, on page: WebsiteReaderPage) -> (() -> Void)? {
        guard let capability = page.reply, case .thread(let available) = capability,
              case .post(let post) = message.source,
              owner.canReply(to: page, from: link, in: state), owner.replyPhase.canEdit,
              owner.replyDraft == nil || owner.replyDraft?.destination.resource == .thread(available.thread) else { return nil }
        return {
            if !busy, owner.beginReply(to: page, from: link, quote: available.quotable_posts.contains(post) ? post : nil, in: state) {
                showsReply = true; replyWriting = true
            }
        }
    }

    private var replyPreview: WebsiteReaderMessage? {
        guard let page, let draft = owner.replyDraft, draft.destination.resource == page.resource,
              case .thread(_, let quote?) = draft.destination else { return nil }
        return page.messages.first { $0.source == .post(quote) }
    }

    private func quoteIdentifier(_ message: WebsiteReaderMessage) -> String {
        switch message.source {
        case .post(let post): "website-quote-" + post.value
        case .conversationMessage: ""
        }
    }

    private func entryIdentifier(_ entry: WebsiteReaderReference) -> String {
        let qualified = link.id + ":" + link.generation + ":"
        switch entry.resource {
        case .thread(let id): return "website-index-entry-xenforo_thread:" + qualified + id.value
        case .conversation(let id): return "website-index-entry-xenforo_conversation:" + qualified + id.value
        case nil: return "website-index-entry"
        }
    }

    private var hasInfoActions: Bool {
        guard let page, page.state == .ready else { return false }
        return page.previous != nil || page.next != nil ||
            owner.watchAvailability(on: page, from: link, in: state) != nil
    }

    private var showsArticle: Bool {
        context?.permitsPublication(in: state) == true && owner.context == context && owner.link == link && !owner.retired &&
            !managing && login == nil && !showsSearch && !showsDiscussionCreation && !showsConversationCreation &&
            page?.state == .ready && page?.kind == .discussion
    }

    private var readerTitle: String {
        if managing { return localized("Information") }
        guard admittedScope == state.personalPresentationScope, owner.link == link, !owner.retired else { return "" }
        if showsSearch, !owner.retired, owner.link == link, owner.context?.permitsPublication(in: state) == true {
            return searchTitle
        }
        guard context?.permitsPublication(in: state) == true else {
            return resumeRoute.address == link.base_url ? link.name : ""
        }
        if let title = privateConversationTitle, !title.isEmpty { return title }
        if let page, page.state == .ready, !managing {
            if page.kind == .conversationIndex { return link.signedInLabel }
            if page.url == link.base_url { return page.community?.name ?? retainedRootIdentity?.community?.name ?? link.name }
            if showsArticle, openingPost(on: page) != nil { return "" }
            if !page.title.isEmpty { return page.title }
        }
        return resumeRoute.address == link.base_url ? retainedRootIdentity?.community?.name ?? link.name : ""
    }

    private var privateConversationTitle: String? {
        guard !managing, context?.permitsPublication(in: state) == true,
              owner.context == context, owner.link == link, !owner.retired else { return nil }
        if let page, page.state == .ready, page.kind == .privateConversation { return page.title }
        if case .conversation(let failed)? = failure { return failed.title }
        return nil
    }

    private var removalAction: String {
        link.read_mode == .deviceDocument || link.hasSavedWebsiteSession || page?.verifiedSourceName != nil ? "Disconnect" : "Remove website"
    }

    private var accessStatus: String {
        if link.read_mode == .deviceDocument { return localized("Reading from this device. Website actions stay in the browser.") }
        if let name = page?.verifiedSourceName { return localized("Signed in as {0}", name) }
        switch page?.state {
        case .unsupported?: return localized("Page unavailable")
        case .needsSignIn?: return localized("Sign-in required to read this page")
        case .needsInteraction?: return localized("Website check needed")
        case .ready?: return localized("Reading without signing in")
        case .unavailable?, nil: return localized("Sign-in not confirmed")
        }
    }

    private func refreshPrivateConversation(_ current: WebsiteReaderPage, at url: String) {
        guard current.kind == .privateConversation, let resource = current.resource, case .conversation(let conversation) = resource,
              page?.resource == resource else { return }
        run { await load(url, refreshingConversation: conversation) }
    }

    private func navigatePage(_ url: String, on current: WebsiteReaderPage) {
        if current.kind == .privateConversation { refreshPrivateConversation(current, at: url) }
        else { run { await load(url, continuing: current.resource) } }
    }

    private func openDiscovery(_ entry: WebsiteReaderReference) {
        guard let target = websiteReaderAddress(entry.url, baseURL: link.base_url),
              context?.permitsPublication(in: state) == true, owner.context == context, !owner.retired else { return }
        destination = WebsiteReaderRoute(address: target, resource: entry.resource, post: entry.post)
    }

    private func restoredPrivateMessage(on page: WebsiteReaderPage) -> XenForoConversationMessageID? {
        guard page.state == .ready, page.kind == .privateConversation else { return nil }
        if let initialMessage, page.messages.contains(where: { $0.source == .conversationMessage(initialMessage) }) { return initialMessage }
        if let saved = suspendedPosition, saved.url == page.url,
           let message = page.messages.first(where: { $0.id == saved.message }),
           case .conversationMessage(let child) = message.source { return child }
        if let fragment = URL(string: currentURL)?.fragment,
           let message = page.messages.first(where: { $0.id == fragment }),
           case .conversationMessage(let child) = message.source { return child }
        return page.restoredPrivateMessage(from: link.positions)
    }

    @MainActor private func load(_ url: String, continuing parent: XenForoResource? = nil, refreshingConversation: XenForoConversationID? = nil, explicitlyRequested: Bool = false) async {
        guard !busy, let admitted = context, admitted.permitsPublication(in: state),
              owner.context == admitted, owner.link == link, !owner.retired else { return }
        if explicitlyRequested { owner.refreshSearchAvailability() }
        attemptedActivityContinuation = nil
        let selected = link
        let requested = resumeRoute.continuing(to: url, parent: refreshingConversation.map(XenForoResource.conversation) ?? parent)
        let resource = requested.resource
        let refresh: ConversationReadFailure?
        if let refreshingConversation {
            if let page, page.state == .ready, page.kind == .privateConversation, page.resource == .conversation(refreshingConversation) {
                refresh = ConversationReadFailure(conversation: refreshingConversation, url: url, title: page.title)
            } else if case .conversation(let failed)? = failure,
                      failed.conversation == refreshingConversation, failed.url == url {
                refresh = failed
            } else { return }
        } else if case .conversation(let conversation)? = resource {
            refresh = ConversationReadFailure(conversation: conversation, url: url, title: privateConversationTitle ?? "")
        } else { refresh = nil }
        let saved = owner.savedPage(url).flatMap { (try? requested.admitting($0.page)) == nil ? nil : $0 }
        attemptedPreviewRows = saved?.attempts ?? [:]
        channelTopics = saved?.channelTopics
        if page?.url != url { visibleImageRows = [] }
        if let saved { page = saved.page }
        else if let displayed = page, displayed.state == .ready, displayed.resource == resource, resource != nil {
            // Keep the same task and known controls during its refresh. Actual
            // source actions still inspect and authorize through Engine.
            page = displayed
        } else { page = nil }
        pageReadAt = saved?.savedAt ?? Date()
        owner.availableConversationCreation = saved?.conversationCreation
        owner.conversationCreationCheckedAt = saved?.creationCheckedAt
        owner.beginPageRead(url)
        busy = true; failure = nil; currentURL = url; resumeRoute = requested
        defer { if context == admitted { busy = false } }
        do {
            let value = try await owner.readPage(url, resource: resource, member: requested.member, post: requested.post, in: state)
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), link == selected,
                  owner.context == admitted, owner.link == selected, !owner.retired else { return }
            let accepted = try requested.admitting(value)
            if value.state == .ready, value.source_name != selected.source_name {
                owner.clearSourceEditing(); page = nil
                failure = .message(localized("Your website access has changed. Sign in again."))
                return
            }
            let replacement = owner.reusingPreviews(on: value, explicit: explicitlyRequested)
            pageReadAt = Date()
            page = replacement.page; attemptedPreviewRows = replacement.attempts
            channelTopics = value.state == .ready && value.kind == .forumIndex && value.url == selected.base_url ?
                WebsiteChannelTopics(root: value) : nil
            owner.availableConversationCreation = replacement.conversationCreation
            owner.conversationCreationCheckedAt = replacement.creationCheckedAt
            imageReadIdentity = UUID()
            if value.state != .ready {
                owner.clearSourceEditing(); showsReply = false; replyWriting = false
            }
            rememberPage()
            owner.refreshReplyAttachments(on: value)
            owner.reviewedReply(on: value, from: selected, in: state)
            owner.discussionCreation?.reviewed(on: value, in: state)
            currentURL = accepted.address
            resumeRoute = accepted
            if let post = accepted.post, value.messages.contains(where: { $0.source == .post(post) }) {
                visibleMessage = post.value
            } else if let saved = suspendedPosition, saved.url == value.url,
               value.messageForReadPosition(saved.message) != nil {
                visibleMessage = saved.message
            } else {
                visibleMessage = link.positions.first(where: { $0.url == value.url })?.message.value
            }
        } catch {
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), link == selected,
                  owner.context == admitted, owner.link == selected, !owner.retired else { return }
            let denied = (error as? BasstokAPIError).map { [401, 403, 404].contains($0.status) } == true
            if denied { owner.clearSourceEditing(); page = nil }
            if shouldPresentReadRefreshFailure(error, hasSavedData: page != nil, explicitlyRequested: explicitlyRequested) {
                if let refresh { failure = .conversation(refresh) }
                else { failure = .message(localized("Couldn’t refresh this page. Try again.")) }
            }
        }
    }

    @MainActor private func loadTopicContinuation() async {
        guard !busy, let root = page, root.state == .ready, root.kind == .forumIndex,
              root.url == link.base_url, root.next == nil, channelTopics?.next != nil,
              let admitted = context, admitted.permitsPublication(in: state), owner.context == admitted,
              owner.link == link, !owner.retired else { return }
        let selected = link
        busy = true
        defer { if context == admitted { busy = false } }
        func current() -> Bool {
            !Task.isCancelled && context == admitted && admitted.permitsPublication(in: state) &&
                owner.context == admitted && owner.link == selected && link == selected && !owner.retired && page?.url == root.url
        }
        do {
            // Directory-only pages may need another exact source-issued child.
            // Each visible-boundary increment has at most four serial reads.
            for _ in 0..<4 {
                guard current(), let url = channelTopics?.next else { return }
                let source = try await owner.readPage(url, resource: nil, activatesPage: false, in: state)
                guard current(), channelTopics?.next == url else { return }
                if source.state == .needsSignIn || source.state == .needsInteraction ||
                    source.state == .ready && source.source_name != selected.source_name {
                    owner.clearSourceEditing(); page = nil; channelTopics = nil
                    failure = .message(localized("Your website access has changed. Sign in again.")); return
                }
                try channelTopics?.receive(source)
                if appendActivity(source) {
                    await loadActivityPreviews(source, admitted: admitted, selected: selected)
                    return
                }
            }
            rememberPage()
        } catch {
            guard current() else { return }
            if let error = error as? BasstokAPIError, error.isDefinitivePresentationClosure {
                owner.clearSourceEditing(); page = nil; channelTopics = nil
                failure = .message(localized("Your website access has changed. Sign in again.")); return
            }
            failure = .message(localized("Couldn’t load more discussions. Try again."))
        }
    }

    @discardableResult private func appendActivity(_ source: WebsiteReaderPage) -> Bool {
        guard var root = page else { return false }
        var rows = root.recent_activity.isEmpty ? root.forum_highlights : root.recent_activity
        let before = rows.count
        var urls = Set(rows.map(\.url))
        var resources = Set(rows.compactMap(\.resource))
        for row in source.entries {
            guard case .thread? = row.resource, !urls.contains(row.url),
                  row.resource.map({ !resources.contains($0) }) == true else { continue }
            rows.append(row); urls.insert(row.url)
            if let resource = row.resource { resources.insert(resource) }
        }
        root.recent_activity = Array(rows.suffix(400))
        for row in source.entries { attemptedPreviewRows[row.url] = Date() }
        let retained = Set(root.recent_activity.map(\.url))
        attemptedPreviewRows = attemptedPreviewRows.filter { retained.contains($0.key) }
        page = root; pageReadAt = Date(); failure = nil
        rememberPage()
        return rows.count > before
    }

    @MainActor private func loadActivityPreviews(_ source: WebsiteReaderPage, admitted: WebsiteReaderContext, selected: LinkedWebsite) async {
        let targets = source.previewTargets(excluding: [])
        guard !targets.isEmpty else { return }
        do {
            let updated = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.readLinkedWebsite(selected, url: source.url, presentation: .previews,
                    visibleThreads: targets, timeout: 22)
            }
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state),
                  owner.context == admitted, owner.link == selected, link == selected, !owner.retired,
                  var displayed = page, displayed.url == selected.base_url else { return }
            if updated.state == .needsSignIn || updated.state == .needsInteraction ||
                updated.state == .ready && updated.source_name != selected.source_name {
                owner.clearSourceEditing(); page = nil; channelTopics = nil
                failure = .message(localized("Your website access has changed. Sign in again.")); return
            }
            let enriched = owner.mergingPreviews(from: updated, into: source, requested: Set(targets.map(\.url)))
            for index in displayed.recent_activity.indices {
                if let row = enriched.entries.first(where: { $0.url == displayed.recent_activity[index].url &&
                    $0.resource == displayed.recent_activity[index].resource }) { displayed.recent_activity[index] = row }
            }
            page = displayed; rememberPage()
        } catch {
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state),
                  owner.context == admitted, owner.link == selected, link == selected, !owner.retired else { return }
            if let error = error as? BasstokAPIError, error.isDefinitivePresentationClosure {
                owner.clearSourceEditing(); page = nil; channelTopics = nil
                failure = .message(localized("Your website access has changed. Sign in again."))
            }
        }
    }

    // One source-supplied page per scroll boundary, in the current root's
    // existing bounded read presentation. No route synthesis or background crawl.
    @MainActor private func loadActivityContinuation(_ url: String) async {
        guard !busy, let root = page, root.state == .ready, root.kind == .forumIndex,
              root.url == link.base_url, root.next == url, attemptedActivityContinuation != url,
              let admitted = context, admitted.permitsPublication(in: state), owner.context == admitted,
              owner.link == link, !owner.retired else { return }
        let selected = link
        attemptedActivityContinuation = url
        busy = true
        defer { if context == admitted { busy = false } }
        func sameOwner() -> Bool {
            !Task.isCancelled && context == admitted && admitted.permitsPublication(in: state) &&
                owner.context == admitted && owner.link == selected && link == selected && !owner.retired &&
                page?.url == root.url
        }
        do {
            let source = try await owner.readPage(url, resource: nil, activatesPage: false, in: state)
            guard sameOwner(), page?.next == url else { return }
            if source.state == .needsSignIn || source.state == .needsInteraction ||
                source.state == .ready && source.source_name != selected.source_name {
                owner.clearSourceEditing(); page = nil
                failure = .message(localized("Your website access has changed. Sign in again.")); return
            }
            guard source.state == .ready, source.kind == .recentActivity else {
                failure = .message(localized("Couldn’t refresh this page. Try again.")); return
            }
            page?.next = source.next
            appendActivity(source)
            // Excerpts from this page must be proved through this exact parent,
            // rather than asking the root to vouch for a later page's rows.
            await loadActivityPreviews(source, admitted: admitted, selected: selected)
        } catch {
            guard sameOwner() else { return }
            if let error = error as? BasstokAPIError, error.isDefinitivePresentationClosure {
                owner.clearSourceEditing(); page = nil
                failure = .message(localized("Your website access has changed. Sign in again.")); return
            }
            if page?.next == url { failure = .message(localized("Couldn’t refresh this page. Try again.")) }
        }
    }

    private var optionalReadIdentity: String {
        guard link.read_mode == .server, login == nil, destination == nil, !showsSettings,
              !busy, context != nil, let page, page.state == .ready, owner.isCurrent(page) else { return "" }
        return imageReadIdentity.uuidString
    }

    private var indexImageReadIdentity: String {
        guard page?.kind == .conversationIndex, !optionalReadIdentity.isEmpty else { return "" }
        return optionalReadIdentity + visibleImageRows.sorted().joined(separator: "\n")
    }

    @MainActor private func loadPagePreviews() async {
        guard link.read_mode == .server, !Task.isCancelled, !busy, let current = page, current.state == .ready, owner.isCurrent(current), let admitted = context else { return }
        let selected = link
        let identity = imageReadIdentity
        func stillCurrent() -> Bool {
            !Task.isCancelled && !busy && identity == imageReadIdentity && context == admitted &&
                admitted.permitsPublication(in: state) && owner.context == admitted && owner.link == selected &&
                link == selected && !owner.retired && page?.url == current.url
        }
        // The finite loaded page is filled earlier-first, in batches of twelve.
        // No viewport callback, continuation or full Thread read adds work.
        while stillCurrent() {
            guard let displayed = page else { return }
            var excluded = Set(attemptedPreviewRows.keys)
            if displayed.kind == .forumIndex {
                // A channel overview enriches one bounded leading batch. Later
                // pages use their own exact parent when scrolling admits them.
                excluded.formUnion(displayed.recent_activity.dropFirst(12).map(\.url))
            }
            let targets = displayed.previewTargets(excluding: excluded)
            guard !targets.isEmpty else { return }
            do {
                let updated = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                    try await api.readLinkedWebsite(selected, url: current.url, resource: current.resource,
                        presentation: .previews, visibleThreads: targets, timeout: 22)
                }
                guard stillCurrent() else { return }
                if updated.state == .needsSignIn || updated.state == .needsInteraction || updated.state == .ready && updated.source_name != selected.source_name {
                    page = updated; owner.clearSourceEditing(); attemptedPreviewRows = [:]; return
                }
                for target in targets { attemptedPreviewRows[target.url] = Date() }
                if let displayed = page {
                    page = owner.mergingPreviews(from: updated, into: displayed, requested: Set(targets.map(\.url)))
                }
                rememberPage()
            } catch {
                guard stillCurrent() else { return }
                if let error = error as? BasstokAPIError, [401, 403, 404].contains(error.status) {
                    owner.clearSourceEditing(); page = nil; return
                }
                // Optional failure leaves the existing list and navigation usable.
                // A deliberate refresh can try again; scrolling never spins retries.
                for target in targets { attemptedPreviewRows[target.url] = Date() }
                rememberPage()
                return
            }
        }
    }

    // The existing visible-page task owns optional work. Its link owner keeps
    // proven pixels across page/view changes; a refresh never blanks them.
    private enum ImageReadScope { case identity, page, privateIndex }
    @MainActor private func loadImages(_ scope: ImageReadScope) async {
        guard !busy, let page, page.state == .ready, owner.isCurrent(page), let admitted = context else { return }
        let selected = link
        let identity = imageReadIdentity
        let presentation = owner.sourcePresentationIdentity
        func current() -> Bool {
            !Task.isCancelled && !busy && identity == imageReadIdentity && context == admitted && admitted.permitsPublication(in: state) &&
                owner.context == admitted && owner.link == selected && link == selected && !owner.retired && self.page?.url == page.url &&
                owner.sourcePresentationIdentity == presentation
        }
        var targets: [WebsiteImageTarget] = []
        if scope == .identity, page.url == selected.base_url {
            if managing { targets.append(.community) }
            targets.append(.viewer)
        }
        if scope == .page {
            if let profile = page.member_profile { targets.append(.member(profile.member)) }
            targets.append(.forum)
            for message in page.messages {
                switch (page.resource, message.source) {
                case (.thread(let thread)?, .post(let post)): targets.append(.postAuthor(thread, post))
                case (.conversation(let conversation)?, .conversationMessage(let child)): targets.append(.conversationMessageAuthor(conversation, child))
                default: continue
                }
            }
        }
        if scope == .privateIndex, page.kind == .conversationIndex {
            targets += (page.entries + page.recent_activity + page.forum_highlights).filter {
                $0.presentation?.isForum != true && visibleImageRows.contains($0.url)
            }.map { .indexEntry($0.url) }
        }
        for target in targets {
            guard current() else { return }
            do { try await owner.readImage(target, on: page, in: state) }
            catch { if !current() { return } }
        }
    }

    @MainActor private func beginLogin() async {
        guard !busy, let admitted = context, admitted.permitsPublication(in: state),
              owner.context == admitted, owner.link == link, !owner.retired else { return }
        let selected = link
        if selected.read_mode == .deviceDocument {
            login = WebsiteLoginAttempt(link: selected, url: resumeRoute.address, context: admitted,
                consent: .deviceDocument, browser: owner.deviceBrowser)
            return
        }

        busy = true
        page = nil
        failure = nil
        defer { if context == admitted { busy = false } }
        do {
            let value = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.beginWebsiteAuthorization(selected.id)
            }
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), link == selected,
                  owner.replace(value, under: admitted) else { return }
            link = value
            login = WebsiteLoginAttempt(link: value, url: resumeRoute.address, context: admitted,
                consent: selected.consent_version == "website-server-browser-access-1" ? .browserAccess : .signedInSession)
        } catch {
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state) else { return }
            failure = .message(localized("Couldn’t start website sign-in. Try again."))
        }
    }

    @MainActor private func reconcileLogin() async {
        guard let admitted = context, admitted.permitsPublication(in: state),
              owner.context == admitted, owner.link == link, !owner.retired else { return }
        busy = true
        defer { if context == admitted { busy = false } }
        do {
            let values = try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.linkedWebsites()
            }
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state),
                  let selected = values.first(where: { $0.id == link.id }),
                  owner.replace(selected, under: admitted) else { return }
            link = selected
            state.websiteConnectionChanged(selected)
        } catch {
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state) else { return }
            page = nil
            failure = .message(localized("Couldn’t refresh website access. Try again."))
        }
    }

    @MainActor private func savePosition() async {
        guard let admitted = context, admitted.permitsPublication(in: state), let page,
              let message = page.messageForReadPosition(visibleMessage),
              let source = page.messages.first(where: { $0.id == message })?.source else { return }
        let selected = link
        do {
            try await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state), link == selected,
                  owner.context == admitted, owner.link == selected, !owner.retired,
                  self.page?.url == page.url, self.page?.messageForReadPosition(message) == message else { return }
            try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.setWebsiteReadPosition(selected, url: page.url, message: source)
            }
        } catch {}
    }

    @MainActor private func disconnect() async {
        guard !busy, let admitted = context, admitted.permitsPublication(in: state),
              owner.context == admitted, owner.link == link, !owner.retired else { return }
        let selected = link
        busy = true
        page = nil; login = nil
        defer { if context == admitted { busy = false } }
        do {
            try await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.removeLinkedWebsite(selected.id)
            }
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state) else { return }
            page = nil; login = nil
            state.websiteConnectionChanged(selected, removed: true)
            owner.retire()
            suspendedPosition = nil
            dismiss()
        } catch {
            guard !Task.isCancelled, context == admitted, admitted.permitsPublication(in: state) else { return }
            failure = .message(localized("Couldn’t disconnect this website. Try again."))
        }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        operation?.cancel()
        operation = Task { await action() }
    }

    private func rememberPage() {
        guard let page, context?.permitsPublication(in: state) == true, owner.link == link else { return }
        owner.remember(.init(page: page, attempts: attemptedPreviewRows, savedAt: pageReadAt,
            conversationCreation: owner.availableConversationCreation?.url == page.url ? owner.availableConversationCreation : nil,
            creationCheckedAt: page.kind == .conversationIndex ? owner.conversationCreationCheckedAt : nil,
            channelTopics: channelTopics))
    }

    private func invalidate(preservingList: Bool = false) {
        if preservingList { rememberPage() }
        let retainsList = preservingList && !owner.retired && context?.permitsPublication(in: state) == true &&
            owner.link == link && page?.state == .ready && page?.messages.isEmpty == true
        visibleImageRows = []
        if !retainsList { attemptedPreviewRows = [:]; channelTopics = nil }
        activityBottomVisible = false
        operation?.cancel()
        operation = nil
        if let admitted = context, owner.context == admitted, let page, owner.attachmentPreview?.pageURL == page.url {
            owner.clearAttachment()
        }
        presentedAttachment = nil
        imageReadIdentity = UUID()
        context = nil
        if !retainsList { page = nil }
        login = nil
        failure = nil
        currentURL = ""
        visibleMessage = nil
        consent = false
        disconnectConfirmation = false
        busy = false
    }
}

// The existing reader owns this browser lifetime, never a cookie copy or relay.
// It has no page cache; parsed presentation stays in WebsiteReaderOwner.
@MainActor final class WebsiteBrowserSession: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private var reading = false
    private var closed = false
    private var readCompletion: (UUID, CheckedContinuation<String, any Error>)?
    private var readDeadline: Task<Void, Never>?
    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
    }

    func retainDetachedView() { webView.navigationDelegate = self }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Hidden retained pages cannot initiate another browsing journey.
        navigationAction.targetFrame?.isMainFrame == false ? .allow : .cancel
    }

    func close() {
        closed = true
        if let pending = readCompletion { finishRead(pending.0, .failure(CancellationError())) }
        webView.stopLoading()
        webView.evaluateJavaScript("globalThis.basstokReadAbort?.abort()", in: nil, in: .defaultClient) { _ in }
        webView.navigationDelegate = nil
    }

    private func finishRead(_ id: UUID, _ result: Result<String, any Error>) {
        guard let pending = readCompletion, pending.0 == id else { return }
        readCompletion = nil; readDeadline?.cancel(); readDeadline = nil
        pending.1.resume(with: result)
    }

    func document(url: String, baseURL: String) async throws -> WebsiteDeviceDocument {
        var fixture = false
        var fixturePage = ""
        guard !closed, !reading, websiteReaderAddress(url, baseURL: baseURL) == url,
              let current = webView.url, fixture || websiteReaderAddress(current.absoluteString, baseURL: baseURL) != nil else {
            throw BasstokTransportError.invalidResponse
        }
        reading = true
        defer { reading = false }
        try Task.checkCancellation()
        // An isolated content world prevents page scripts replacing fetch or
        // DOM parsing. Source passwords, cookies and executable/form data stay
        // on the phone. Only one bounded, explicit page read is transferred.
        let script = """
            const limit = 1048576;
            const destination = new URL(target), base = new URL(root);
            if ((!fixture && location.origin !== base.origin) || destination.origin !== base.origin || !destination.pathname.startsWith(base.pathname) ||
                destination.username || destination.password || destination.hash || /%(2f|5c|2e)/i.test(destination.pathname)) throw new Error('address');
            const route = destination.pathname.slice(base.pathname.length).replace(/[/]$/, '');
            if (destination.search && !/^[?]page=[1-9][0-9]{0,19}$/.test(destination.search)) throw new Error('query');
            if (route && !['forums/-/list', 'whats-new', 'whats-new/posts'].includes(route) &&
                !/^(forums|categories|threads)[/]([^/]*[.])?[1-9][0-9]{0,19}([/]page-[1-9][0-9]{0,19})?$/.test(route)) throw new Error('route');
            let source;
            // Test-only controlled navigation still captures and cleans the
            // actual retained WK document; it does not cover network fetch.
            if (fixture) {
                if (!document.documentElement.dataset.fixtureCompleted) throw new Error('check');
                const page = new DOMParser().parseFromString(fixturePage, 'text/html');
                document.documentElement.innerHTML = page.documentElement.innerHTML;
                for (const attribute of [...page.documentElement.attributes]) document.documentElement.setAttribute(attribute.name, attribute.value);
            }
            if (fixture || location.href.split('#')[0] === destination.href) {
                if (new TextEncoder().encode(document.documentElement.outerHTML).length > limit) throw new Error('size');
                source = document.documentElement.cloneNode(true);
            } else {
                const abort = new AbortController(); globalThis.basstokReadAbort = abort;
                const timer = setTimeout(() => abort.abort(), 20000);
                try {
                    const response = await fetch(destination.href, { method: 'GET', credentials: 'same-origin',
                        redirect: 'error', cache: 'no-store', referrerPolicy: 'no-referrer', signal: abort.signal });
                    if (response.url !== destination.href || ![200, 403].includes(response.status) ||
                        !response.headers.get('content-type')?.startsWith('text/html')) throw new Error('response');
                    const reader = response.body.getReader(), parts = []; let size = 0;
                    while (true) {
                        const part = await reader.read(); if (part.done) break;
                        size += part.value.byteLength;
                        if (size > limit) { await reader.cancel(); throw new Error('size'); }
                        parts.push(part.value);
                    }
                    const bytes = new Uint8Array(size); let offset = 0;
                    for (const part of parts) { bytes.set(part, offset); offset += part.byteLength; }
                    source = new DOMParser().parseFromString(new TextDecoder('utf-8', { fatal: true }).decode(bytes), 'text/html').documentElement;
                } finally { clearTimeout(timer); if (globalThis.basstokReadAbort === abort) globalThis.basstokReadAbort = null; }
            }
            source.querySelectorAll('script,style,meta,input,textarea,select,button,iframe,object,embed,[hidden],[aria-hidden="true"]').forEach(node => node.remove());
            source.querySelectorAll('form').forEach(node => node.replaceWith(...node.childNodes));
            const attributes = new Set(['id','class','href','rel','title','alt','hidden','aria-hidden',
                'data-template','data-content-key','data-logged-in','data-xf','data-app','data-content',
                'data-author','data-time','data-user-id','data-tp-primary']);
            for (const node of [source, ...source.querySelectorAll('*')]) {
                for (const attribute of [...node.attributes]) {
                    if (!attributes.has(attribute.name))
                        node.removeAttribute(attribute.name);
                    if (attribute.name === 'href') {
                        try { if ([...new URL(attribute.value, base).searchParams.keys()].some(key => /csrf|token|password|secret|cookie/i.test(key))) node.removeAttribute('href'); }
                        catch { node.removeAttribute('href'); }
                    }
                }
            }
            const html = source.outerHTML;
            if (new TextEncoder().encode(html).length > limit) throw new Error('size');
            return html;
            """
        let id = UUID()
        let html: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readCompletion = (id, continuation)
                readDeadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(22)) } catch { return }
                    self?.finishRead(id, .failure(URLError(.timedOut)))
                    self?.webView.evaluateJavaScript("globalThis.basstokReadAbort?.abort()", in: nil, in: .defaultClient) { _ in }
                }
                webView.callAsyncJavaScript(script, arguments: ["target": url, "root": baseURL, "fixture": fixture, "fixturePage": fixturePage], in: nil, in: .defaultClient) { [weak self] result in
                    self?.finishRead(id, result.flatMap { value in
                        guard let html = value as? String else { return .failure(BasstokTransportError.invalidResponse) }
                        return .success(html)
                    })
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.readCompletion?.0 == id else { return }
                self?.finishRead(id, .failure(CancellationError()))
                self?.webView.evaluateJavaScript("globalThis.basstokReadAbort?.abort()", in: nil, in: .defaultClient) { _ in }
            }
        }
        try Task.checkCancellation()
        guard !closed, !html.isEmpty, html.utf8.count <= 1_048_576 else {
            throw BasstokTransportError.invalidResponse
        }
        return WebsiteDeviceDocument(url: url, html: html)
    }

}

@MainActor struct WebsiteLoginAttempt: Identifiable {
    enum Target: Sendable { case linkedWebsite(LinkedWebsite, WebsiteBrowserConsent), installation(WebsiteInstallation) }
    let target: Target
    let url: String
    let context: WebsiteReaderContext
    let browser: WebsiteBrowserSession
    var store: WKWebsiteDataStore { browser.webView.configuration.websiteDataStore }
    nonisolated let id: String

    init(link: LinkedWebsite, url: String, context: WebsiteReaderContext, consent: WebsiteBrowserConsent = .signedInSession,
         browser: WebsiteBrowserSession? = nil) {
        target = .linkedWebsite(link, consent); self.url = url; self.context = context; id = link.generation
        self.browser = browser ?? WebsiteBrowserSession()
    }
    init(installation: WebsiteInstallation, context: WebsiteReaderContext) {
        target = .installation(installation); url = installation.base_url; self.context = context; id = UUID().uuidString
        browser = WebsiteBrowserSession()
    }
    var link: LinkedWebsite? { if case .linkedWebsite(let link, _) = target { link } else { nil } }
    var browserConsent: WebsiteBrowserConsent {
        switch target { case .linkedWebsite(_, let consent): consent; case .installation: .deviceDocument }
    }
    var baseURL: String {
        switch target { case .linkedWebsite(let link, _): link.base_url; case .installation(let installation): installation.base_url }
    }

    func sessionCookies() async throws -> [WebsiteSessionCookie] {
        let cookies = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        let host = URL(string: baseURL)?.host?.lowercased() ?? ""
        guard !host.isEmpty else { throw BasstokTransportError.invalidResponse }
        let selected = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (host == domain || host.hasSuffix("." + domain)) && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }.map { cookie in
            WebsiteSessionCookie(name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
                expires_at: cookie.expiresDate.map { UInt64(min(253402300799, max(0, $0.timeIntervalSince1970))) } ?? 0,
                secure: cookie.isSecure, http_only: cookie.isHTTPOnly)
        }
        guard !selected.isEmpty, selected.count <= 32,
              selected.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count + $1.domain.utf8.count + $1.path.utf8.count }) <= 32768 else {
            throw BasstokTransportError.invalidResponse
        }
        return selected
    }
}

enum WebsiteBrowserVerification: Equatable {
    case verified
    case discussionRequired(String)
    case unconfirmed(String)
}

struct WebsiteBrowserPageSelection {
    private(set) var address: String?
    private(set) var unsupportedAddress: String?

    var canVerify: Bool { address != nil && address != unsupportedAddress }

    mutating func navigated(to url: URL?, baseURL: String) {
        address = url.flatMap { websiteReaderAddress($0.absoluteString, baseURL: baseURL) }
    }

    mutating func received(_ result: WebsiteBrowserVerification, for target: String) {
        if case .discussionRequired = result { unsupportedAddress = target }
    }
}

struct WebsiteLoginView: View {
    @Environment(\.dismiss) private var dismiss
    let attempt: WebsiteLoginAttempt
    let finished: (String, [WebsiteSessionCookie]) async -> WebsiteBrowserVerification
    @State private var failure: String?
    @State private var busy = false
    @State private var cancelled = false
    @State private var transfer: Task<Void, Never>?
    @State private var selection = WebsiteBrowserPageSelection()

    var body: some View {
        NavigationStack {
            Group {
                if let url = URL(string: attempt.url), url.scheme == "https", url.host == URL(string: attempt.baseURL)?.host {
                    WebsiteLoginBrowser(url: url, browser: attempt.browser, navigated: { target in
                        selection.navigated(to: target, baseURL: attempt.baseURL)
                        if selection.canVerify { failure = nil }
                    }, failed: {
                        failure = localized("The website could not be loaded. Cancel and try again, or open it in Safari.")
                    }) { selection.navigated(to: nil, baseURL: attempt.baseURL); failure = localized("This website uses a different address. Add the final address shown in your browser.") }
                        .allowsHitTesting(!busy)
                } else {
                    ContentUnavailableView(localized("Website address is unavailable"), systemImage: "globe")
                }
            }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 8) {
                        if busy {
                            ProgressView(localized(attempt.browserConsent == .deviceDocument ? "Opening this page in Basstok" : "Checking this page with Basstok’s server"))
                        } else {
                            Text(failure ?? localized(attempt.browserConsent == .deviceDocument
                                ? "Complete the website’s check, then tap Done to read in Basstok. Pages are shared with Basstok; passwords and cookies stay on this device."
                                : attempt.browserConsent == .browserAccess
                                ? "Complete the website’s check, then tap Done. Basstok’s server must still be able to read this website."
                                : "Open a post or private message, then tap Done. Signing in on the home page alone does not connect the reader."))
                                .accessibilityIdentifier("website-browser-feedback")
                            if let address = selection.address, let url = URL(string: address) {
                                Text((url.host ?? "") + url.path).lineLimit(2).privacySensitive()
                            }
                        }
                    }.font(.footnote).foregroundStyle(.secondary).padding().frame(maxWidth: .infinity).background(.bar)
                }
                .navigationTitle(URL(string: attempt.baseURL)?.host ?? localized("Website sign-in"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(localized("Cancel")) { cancelled = true; dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(localized("Done")) {
                            guard selection.canVerify, let target = selection.address else { return }
                            busy = true
                            failure = nil
                            transfer = Task { @MainActor in
                                do {
                                    let selected: [WebsiteSessionCookie]
                                    if attempt.browserConsent == .deviceDocument { selected = [] }
                                    else { selected = try await attempt.sessionCookies() }
                                    guard !Task.isCancelled, !cancelled else { return }
                                    let result = await finished(target, selected)
                                    guard !Task.isCancelled, !cancelled else { return }
                                    busy = false
                                    selection.received(result, for: target)
                                    switch result {
                                    case .verified: dismiss()
                                    case .discussionRequired(let message), .unconfirmed(let message): failure = message
                                    }
                                } catch {
                                    guard !Task.isCancelled, !cancelled else { return }
                                    busy = false
                                    failure = localized(attempt.browserConsent == .deviceDocument ? "This page could not be opened in Basstok. Complete the website’s check and try Done again." : "This website’s login session could not be transferred. Open it in your browser instead.")
                                }
                            }
                        }
                        .disabled(busy || !selection.canVerify)
                    }
                }
                .onDisappear { cancelled = true; transfer?.cancel(); transfer = nil }
        }
    }
}

struct WebsiteLoginBrowser: UIViewRepresentable {
    let url: URL
    let browser: WebsiteBrowserSession
    var navigated: (URL?) -> Void = { _ in }
    var failed: () -> Void = {}
    let blocked: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(origin: url, browser: browser, navigated: navigated, failed: failed, blocked: blocked) }
    func makeUIView(context: Context) -> WKWebView {
        let view = browser.webView
        let configuration = view.configuration
        view.navigationDelegate = context.coordinator
        if view.url == url { navigated(view.url); return view }
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        coordinator.browser?.retainDetachedView()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let origin: URL
        weak var browser: WebsiteBrowserSession?
        let navigated: (URL?) -> Void
        let failed: () -> Void
        let blocked: () -> Void
        init(origin: URL, browser: WebsiteBrowserSession? = nil, navigated: @escaping (URL?) -> Void = { _ in }, failed: @escaping () -> Void = {}, blocked: @escaping () -> Void) {
            self.origin = origin; self.browser = browser; self.navigated = navigated; self.failed = failed; self.blocked = blocked
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            if navigationAction.targetFrame?.isMainFrame != false {
                navigated(nil)
                guard let target = navigationAction.request.url, target.scheme == "https", target.host == origin.host,
                      (target.port ?? 443) == (origin.port ?? 443), target.user == nil, target.password == nil else {
                    blocked(); return .cancel
                }
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { navigated(webView.url) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { navigated(nil); failed() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { navigated(nil); failed() }
    }
}


// Same native writing control and Save/Cancel hierarchy as published native
// text. The reader owns the exact XenForo draft, preparation and uncertain Save.
private struct WebsitePostTextEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let owner: WebsiteReaderOwner
    let finished: (String, XenForoPostEditTarget) -> Void
    @State private var discard = false
    @FocusState private var writing: Bool
    private var draft: WebsitePostEditDraft? { owner.postEdit }
    private var current: Bool { !owner.retired && owner.context?.permitsPublication(in: state) == true }
    private var hasChanges: Bool { draft.map { $0.text != $0.original } == true }
    var body: some View {
        NavigationStack {
            ChatKeyboardViewport {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let draft, current {
                            if draft.phase == .loading { ProgressView("Opening editor…") }
                            else if draft.phase == .editing || !draft.digest.isEmpty {
                                PostTextInput(text: Binding(get: { owner.postEdit?.text ?? "" }, set: owner.editPostText),
                                    focused: $writing, editable: draft.phase == .editing,
                                    accessibilityID: "website-edit-text", prompt: "Text")
                            }
                            if draft.editTooLong {
                                Text("That change exceeds the 16 KB limit. Your previous text was kept.")
                                    .font(.footnote).foregroundStyle(.red)
                            }
                            outcome(draft)
                        }
                    }.padding().readableColumn()
                }.scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Edit").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasChanges { discard = true }
                        else { owner.clearPostEdit(); dismiss() }
                    }.disabled(draft?.phase == .saving).accessibilityIdentifier("website-edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { writing = false; owner.savePostEdit(in: state) } label: {
                        if draft?.phase == .saving { ProgressView().accessibilityLabel("Saving changes") }
                        else { Text("Save").fontWeight(.semibold) }
                    }.disabled(!current || draft?.phase != .editing || !hasChanges || draft?.editTooLong == true ||
                            draft?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                        .accessibilityIdentifier("website-edit-save")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer(); Button("Done") { writing = false }
                }
            }
            .interactiveDismissDisabled(hasChanges || draft?.phase == .saving)
            .confirmationDialog("Discard Changes?", isPresented: $discard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { owner.clearPostEdit(); dismiss() }
                Button("Keep Editing", role: .cancel) { }
            }
            .onChange(of: current) { _, valid in if !valid { owner.clearPostEdit(); dismiss() } }
            .onChange(of: owner.postEdit?.id) { _, id in if id == nil { dismiss() } }
            .onChange(of: draft?.phase) { _, phase in
                if case .saved(let address)? = phase, let draft { finished(address, draft.target) }
            }
        }
    }
    @ViewBuilder private func outcome(_ draft: WebsitePostEditDraft) -> some View {
        switch draft.phase {
        case .loading, .editing, .saved, .saving: EmptyView()
        case .websiteOnly:
            Text("Edit this post on the website to preserve its formatting and attachments.")
                .accessibilityIdentifier("website-edit-website-only")
            websiteLink(draft)
        case .notSaved(let failure):
            Text(failure == .stateChanged ? "This post changed on the website. Your text is still here." :
                "Couldn’t open this post for editing. Your text is still here.")
            if draft.digest.isEmpty {
                Button("Try Again") { owner.readPostEdit(in: state) }.accessibilityIdentifier("website-edit-retry")
            }
            websiteLink(draft)
        case .unconfirmed:
            Text("Your changes may have been saved. Check the post before making another edit.")
                .accessibilityIdentifier("website-edit-unconfirmed")
            if let url = URL(string: draft.target.url) { Link("View Post on Website", destination: url) }
            websiteLink(draft)
        }
    }
    @ViewBuilder private func websiteLink(_ draft: WebsitePostEditDraft) -> some View {
        if let url = URL(string: draft.websiteURL) {
            Link("Edit on Website", destination: url).accessibilityIdentifier("website-edit-open-website")
        }
    }
}
