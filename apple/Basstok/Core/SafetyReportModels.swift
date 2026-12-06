import Foundation


// A report references its exact existing owner;
// it never grants access to that resource or to private Chat history.
enum SafetyReportSubject: Hashable, Sendable {
    case content(String)
    case comment(contentID: String, commentID: String)
    case member(String)
    case chat(String)
    case message(chatID: String, messageID: String)
    case personalChat(ChatLocator)
    case personalMessage(ChatLocator, messageID: String)

    var kind: SafetySubjectKind {
        switch self {
        case .content: .content
        case .comment: .comment
        case .member: .member
        case .chat, .personalChat: .chat
        case .message, .personalMessage: .message
        }
    }
    var subjectID: String {
        switch self {
        case .content(let id), .member(let id), .chat(let id): id
        case .comment(_, let id), .message(_, let id), .personalMessage(_, let id): id
        case .personalChat(let chat): chat.chatID
        }
    }
    var parentID: String? {
        switch self {
        case .content, .member, .chat, .personalChat: nil
        case .comment(let id, _), .message(let id, _): id
        case .personalMessage(let chat, _): chat.chatID
        }
    }
    var personalChatLocator: ChatLocator? {
        switch self {
        case .personalChat(let chat), .personalMessage(let chat, _): chat
        default: nil
        }
    }
    var label: String {
        switch self {
        case .content: localized("Story")
        case .comment: localized("Reply")
        case .member: localized("Member")
        case .chat, .personalChat: localized("Chat")
        case .message, .personalMessage: localized("Message")
        }
    }

    init(kind: SafetySubjectKind, id: String, parentID: String?, chatOwnerAccountID: String?) throws {
        guard ActivityPush.validReference(id), parentID.map(ActivityPush.validReference) ?? true,
              chatOwnerAccountID.map(ActivityPush.validReference) ?? true else {
            throw BasstokTransportError.invalidResponse
        }
        switch (kind, parentID, chatOwnerAccountID) {
        case (.content, nil, nil): self = .content(id)
        case (.comment, let parent?, nil): self = .comment(contentID: parent, commentID: id)
        case (.member, nil, nil): self = .member(id)
        case (.chat, nil, nil): self = .chat(id)
        case (.message, let parent?, nil): self = .message(chatID: parent, messageID: id)
        case (.chat, nil, let owner?): self = .personalChat(.init(ownerAccountID: owner, chatID: id))
        case (.message, let parent?, let owner?):
            self = .personalMessage(.init(ownerAccountID: owner, chatID: parent), messageID: id)
        default: throw BasstokTransportError.invalidResponse
        }
    }
}

extension SafetyReportReason {
    static let choices: [Self] = [.spam, .harassment, .hate, .sexualContent, .violence, .other]
    var label: String {
        switch self {
        case .spam: localized("Spam")
        case .harassment: localized("Harassment")
        case .hate: localized("Hate")
        case .sexualContent: localized("Sexual Content")
        case .violence: localized("Violence")
        case .other: localized("Other")
        }
    }
}

struct SafetyReport: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let reporterMemberID: String
    let reporterAccountID: String?
    let subject: SafetyReportSubject
    let reason: SafetyReportReason
    let details: String?
    let createdAt: String

    private enum CodingKeys: String, CodingKey {
        case id, reason, details
        case reporterMemberID = "reporter_member_id", subjectKind = "subject_kind"
        case subjectID = "subject_id", parentID = "parent_id", createdAt = "created_at"
        case reporterAccountID = "reporter_account_id", chatOwnerAccountID = "chat_owner_account_id"
        case resolvedAt = "resolved_at", resolvedBy = "resolved_by_member_id", resolution
    }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        reporterMemberID = try fields.decode(String.self, forKey: .reporterMemberID)
        reporterAccountID = try fields.decodeIfPresent(String.self, forKey: .reporterAccountID)
        subject = try SafetyReportSubject(kind: fields.decode(SafetySubjectKind.self, forKey: .subjectKind),
            id: fields.decode(String.self, forKey: .subjectID), parentID: fields.decodeIfPresent(String.self, forKey: .parentID),
            chatOwnerAccountID: fields.decodeIfPresent(String.self, forKey: .chatOwnerAccountID))
        reason = try fields.decode(SafetyReportReason.self, forKey: .reason)
        details = try fields.decodeIfPresent(String.self, forKey: .details)
        createdAt = try fields.decode(String.self, forKey: .createdAt)
        guard ActivityPush.validReference(id), ActivityPush.validReference(reporterMemberID),
              (reporterAccountID != nil) == (subject.personalChatLocator != nil),
              reporterAccountID.map(ActivityPush.validReference) ?? true,
              createdAt.basstokDate != nil, details.map({ !$0.isEmpty && $0.utf8.count <= 2000 }) ?? true,
              try fields.decodeIfPresent(String.self, forKey: .resolvedAt) == nil,
              try fields.decodeIfPresent(String.self, forKey: .resolvedBy) == nil,
              try fields.decodeIfPresent(String.self, forKey: .resolution) == nil else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(reporterMemberID, forKey: .reporterMemberID)
        try fields.encodeIfPresent(reporterAccountID, forKey: .reporterAccountID)
        try fields.encodeIfPresent(subject.personalChatLocator?.ownerAccountID, forKey: .chatOwnerAccountID)
        try fields.encode(subject.kind, forKey: .subjectKind)
        try fields.encode(subject.subjectID, forKey: .subjectID)
        try fields.encodeIfPresent(subject.parentID, forKey: .parentID)
        try fields.encode(reason, forKey: .reason)
        try fields.encodeIfPresent(details, forKey: .details)
        try fields.encode(createdAt, forKey: .createdAt)
    }
}

struct SafetyReportOpening: Identifiable {
    let id = UUID()
    let subject: SafetyReportSubject
    let fence: AppState.PresentationPublicationFence
}

// This source-issued report control opens the source's own form. It carries
// XenForo identity and never becomes a canonical Basstok safety report.
struct XenForoPostReportTarget: Decodable, Sendable {
    let thread: XenForoThreadID
    let post: XenForoPostID
    let url: String
}
