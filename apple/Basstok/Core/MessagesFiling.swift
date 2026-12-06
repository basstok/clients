import Foundation
import Observation

private struct FilingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func filingKeys(_ decoder: Decoder, required: Set<String>, optional: Set<String> = []) throws {
    let keys = Set(try decoder.container(keyedBy: FilingKey.self).allKeys.map(\.stringValue))
    guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else {
        throw BasstokTransportError.invalidResponse
    }
}

struct MessagesXenForoConversationTarget: Codable, Hashable, Sendable {
    let link_id: String
    let generation: String
    let conversation: XenForoConversationID
}


enum MessagesEntryTarget: Codable, Hashable, Sendable {
    case chat(ChatLocator), texts, faxes, website(String), group(accountID: String, origin: String)
    case xenforoConversation(MessagesXenForoConversationTarget)
    var isCommunity: Bool { switch self { case .website, .group: true; default: false } }
    var isAvailableInRelease: Bool {
        switch self {
        case .website, .xenforoConversation: LinkedWebsiteAvailability.enabled
        case .chat, .group: true
        case .texts, .faxes: false
        }
    }
    var community: MessagesEntryTarget? {
        switch self {
        case .website, .group: self
        case .xenforoConversation(let target): .website(target.link_id)
        default: nil
        }
    }

    var canDeleteFromMessages: Bool {
        switch self {
        case .texts, .faxes: false
        case .chat, .website, .group, .xenforoConversation: true
        }
    }

    var key: String {
        switch self {
        case .chat(let chat): "chat:\(chat.ownerAccountID.utf8.count):\(chat.ownerAccountID)\(chat.chatID)"
        case .texts: "phone_texts"
        case .faxes: "phone_faxes"
        case .website(let id): "website:" + id
        case .group(let account, let origin): "group:\(account.utf8.count):\(account)\(origin)"
        case .xenforoConversation(let target): "xenforo_conversation:" + target.link_id + ":" + target.generation + ":" + target.conversation.value
        }
    }
    var isValid: Bool {
        switch self {
        case .chat(let chat): ActivityPush.validReference(chat.ownerAccountID) && ActivityPush.validReference(chat.chatID) && chat.chatID != "index"
        case .texts, .faxes: true
        case .website(let id): id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        case .xenforoConversation(let target):
            Self.website(target.link_id).isValid && Self.website(target.generation).isValid && Self.validSourceID(target.conversation.value)
        case .group(let account, let origin):
            ActivityPush.validReference(account) && origin.utf8.count <= 2048 && URLComponents(string: origin).map {
                $0.scheme == "https" && $0.host?.isEmpty == false && $0.user == nil && $0.password == nil &&
                    $0.path.isEmpty && $0.query == nil && $0.fragment == nil && $0.url?.absoluteString == origin
            } == true
        }
    }
    private static func validSourceID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 20 && value.first != "0" && value.utf8.allSatisfy { (48...57).contains($0) }
    }
    private enum CodingKeys: String, CodingKey { case type, chat, id, accountID = "account_id", origin }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .type) {
        case "chat":
            try filingKeys(decoder, required: ["type", "chat"])
            try filingKeys(values.superDecoder(forKey: .chat), required: ["owner_account_id", "chat_id"])
            self = .chat(try values.decode(ChatLocator.self, forKey: .chat))
        case "phone_texts": try filingKeys(decoder, required: ["type"]); self = .texts
        case "phone_faxes": try filingKeys(decoder, required: ["type"]); self = .faxes
        case "linked_website":
            try filingKeys(decoder, required: ["type", "id"])
            self = .website(try values.decode(String.self, forKey: .id))
        case "xenforo_conversation":
            try filingKeys(decoder, required: ["type", "link_id", "generation", "conversation"])
            let nested = try decoder.container(keyedBy: FilingKey.self)
            try filingKeys(nested.superDecoder(forKey: FilingKey(stringValue: "conversation")), required: ["value"])
            self = .xenforoConversation(try MessagesXenForoConversationTarget(from: decoder))
        case "saved_group":
            try filingKeys(decoder, required: ["type", "account_id", "origin"])
            self = .group(accountID: try values.decode(String.self, forKey: .accountID), origin: try values.decode(String.self, forKey: .origin))
        default: throw BasstokTransportError.invalidResponse
        }
        guard isValid else { throw BasstokTransportError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        guard isValid else { throw BasstokTransportError.invalidResponse }
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .chat(let chat): try values.encode("chat", forKey: .type); try values.encode(chat, forKey: .chat)
        case .texts: try values.encode("phone_texts", forKey: .type)
        case .faxes: try values.encode("phone_faxes", forKey: .type)
        case .website(let id): try values.encode("linked_website", forKey: .type); try values.encode(id, forKey: .id)
        case .xenforoConversation(let target):
            try values.encode("xenforo_conversation", forKey: .type); try target.encode(to: encoder)
        case .group(let account, let origin):
            try values.encode("saved_group", forKey: .type); try values.encode(account, forKey: .accountID); try values.encode(origin, forKey: .origin)
        }
    }
}

enum MessagesFolder: String, Codable, CaseIterable, Identifiable, Sendable {
    case inbox, archive, trash
    var id: String { rawValue }
    var title: String { switch self { case .inbox: "Messages"; case .archive: "Archive"; case .trash: "Deleted" } }
    var symbol: String { switch self { case .inbox: "tray"; case .archive: "archivebox"; case .trash: "trash" } }
}

enum MessagesSection: String, Sendable { case all, messages, communities, xenforoConversations = "xenforo_conversations" }

struct XenForoConversationIndex: Codable, Equatable, Sendable {
    let url: String
    private enum CodingKeys: String, CodingKey { case url }
    init(url: String) { self.url = url }
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["url"])
        url = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .url)
        guard url.utf8.count <= 2048, let parts = URLComponents(string: url), parts.scheme == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              !url.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 })
        else { throw BasstokTransportError.invalidResponse }
    }
}

struct MessagesConversationIndexFailure: Decodable, Equatable, Identifiable, Sendable {
    let linkID: String
    var website: MessagesEntryTarget { .website(linkID) }
    let generation: String
    let cursor: String
    var id: MessagesEntryTarget { website }
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["link_id", "generation", "cursor"])
        let values = try decoder.container(keyedBy: FilingKey.self)
        linkID = try values.decode(String.self, forKey: FilingKey(stringValue: "link_id"))
        generation = try values.decode(String.self, forKey: FilingKey(stringValue: "generation"))
        cursor = try values.decode(String.self, forKey: FilingKey(stringValue: "cursor"))
        guard website.isValid, generation.utf8.count == 64,
              generation.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }), MessagesEntryPage.validCursor(cursor)
        else { throw BasstokTransportError.invalidResponse }
    }
}

struct MessagesEntryFiling: Decodable, Equatable, Sendable {
    let target: MessagesEntryTarget
    let folder: MessagesFolder
    let revision: UInt64
    let selectionLabel: String?
    let sourceURL: String?
    let observedAt: UInt64
    private enum CodingKeys: String, CodingKey { case target, folder, revision, selectionLabel = "selection_label", sourceURL = "source_url", observedAt = "observed_at" }
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["target", "folder", "revision"], optional: ["source_url", "selection_label", "observed_at"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        target = try values.decode(MessagesEntryTarget.self, forKey: .target)
        folder = try values.decode(MessagesFolder.self, forKey: .folder)
        revision = try values.decode(UInt64.self, forKey: .revision)
        selectionLabel = try values.decodeIfPresent(String.self, forKey: .selectionLabel)
        sourceURL = try values.decodeIfPresent(String.self, forKey: .sourceURL)
        observedAt = try values.decodeIfPresent(UInt64.self, forKey: .observedAt) ?? 0
        if case .xenforoConversation = target {
            guard sourceURL != nil else { throw BasstokTransportError.invalidResponse }
        } else {
            guard sourceURL == nil, selectionLabel == nil else { throw BasstokTransportError.invalidResponse }
        }
        guard revision > 0 || folder == .inbox, observedAt <= 253_402_300_799_999,
              selectionLabel.map({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) }) ?? true
        else { throw BasstokTransportError.invalidResponse }
    }
}

struct MessagesRootEntry: Decodable, Equatable, Identifiable, Sendable {
    let target: MessagesEntryTarget
    let folder: MessagesFolder
    let revision: UInt64
    let selectionLabel: String?
    let sourceURL: String?
    let observedAt: UInt64
    var conversationIndex: XenForoConversationIndex?
    var conversation: XenForoConversationPresentation?
    var unread: Bool?
    let chat: Chat?
    let website: LinkedWebsite?
    let group: SavedCommunity?
    var canPermanentlyDelete: Bool {
        guard folder == .trash, case .chat = target, let chat else { return false }
        return chat.phoneNumber == nil && chat.callingAddress == nil
    }
    var id: MessagesEntryTarget { target }
    private enum CodingKeys: String, CodingKey { case target, folder, revision, chat, website, group, conversation, unread, selectionLabel = "selection_label", sourceURL = "source_url", observedAt = "observed_at", conversationIndex = "conversation_index" }
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["target", "folder", "revision"], optional: ["chat", "website", "group", "source_url", "selection_label", "observed_at", "conversation_index", "conversation", "unread"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        target = try values.decode(MessagesEntryTarget.self, forKey: .target)
        folder = try values.decode(MessagesFolder.self, forKey: .folder)
        revision = try values.decode(UInt64.self, forKey: .revision)
        selectionLabel = try values.decodeIfPresent(String.self, forKey: .selectionLabel)
        sourceURL = try values.decodeIfPresent(String.self, forKey: .sourceURL)
        observedAt = try values.decodeIfPresent(UInt64.self, forKey: .observedAt) ?? 0
        conversationIndex = try values.decodeIfPresent(XenForoConversationIndex.self, forKey: .conversationIndex)
        conversation = try values.decodeIfPresent(XenForoConversationPresentation.self, forKey: .conversation)
        unread = try values.decodeIfPresent(Bool.self, forKey: .unread)
        chat = try values.decodeIfPresent(Chat.self, forKey: .chat)
        website = try values.decodeIfPresent(LinkedWebsite.self, forKey: .website)
        group = try values.decodeIfPresent(SavedCommunity.self, forKey: .group)
        if let conversationIndex {
            guard case .xenforoConversation = target, let website, sourceURL != nil, selectionLabel != nil, folder == .inbox,
                  websiteReaderAddress(conversationIndex.url, baseURL: website.base_url) == conversationIndex.url
            else { throw BasstokTransportError.invalidResponse }
        }
        if conversation != nil || unread != nil {
            guard case .xenforoConversation = target, let website, conversationIndex != nil,
                  ([conversation?.image, conversation?.latest_url].compactMap({ $0 }) +
                    (conversation?.participants.compactMap { $0.profile?.url } ?? [])).allSatisfy({
                      websiteReaderAddress($0, baseURL: website.base_url) == $0
                  }) else { throw BasstokTransportError.invalidResponse }
        }
        guard revision > 0 || folder == .inbox, observedAt <= 253_402_300_799_999,
              selectionLabel.map({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) }) ?? true
        else { throw BasstokTransportError.invalidResponse }
        switch target {
        case .xenforoConversation(let target):
            guard website?.id == target.link_id, website?.generation == target.generation, group == nil, chat == nil,
                  let website, (revision == 0 && sourceURL == nil || sourceURL.map { websiteReaderAddress($0, baseURL: website.base_url) == $0 } == true) else { throw BasstokTransportError.invalidResponse }
        case .chat(let locator):
            guard let chat, chat.id == locator, website == nil, group == nil, sourceURL == nil, selectionLabel == nil else { throw BasstokTransportError.invalidResponse }
        case .website(let id):
            guard let website, website.id == id, chat == nil, group == nil, sourceURL == nil, selectionLabel == nil else { throw BasstokTransportError.invalidResponse }
        case .group(let account, let origin):
            guard let group, group.accountID == account, group.origin == origin, chat == nil, website == nil, sourceURL == nil, selectionLabel == nil else { throw BasstokTransportError.invalidResponse }
        case .texts, .faxes:
            guard chat == nil, website == nil, group == nil, sourceURL == nil, selectionLabel == nil else { throw BasstokTransportError.invalidResponse }
        }
    }
}

struct MessagesEntryPage: Decodable, Sendable {
    let owner: MemberIdentity
    private(set) var items: [MessagesRootEntry]
    let nextCursor: String?
    private(set) var conversationIndexFailures: [MessagesConversationIndexFailure]
    private enum CodingKeys: String, CodingKey { case owner, items, nextCursor = "next_cursor", conversationIndexFailures = "conversation_index_failures" }
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["owner", "items"], optional: ["next_cursor", "conversation_index_failures"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try filingKeys(values.superDecoder(forKey: .owner), required: ["account_id", "member_id"])
        owner = try values.decode(MemberIdentity.self, forKey: .owner)
        items = try values.decode([MessagesRootEntry].self, forKey: .items)
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
        conversationIndexFailures = try values.decodeIfPresent([MessagesConversationIndexFailure].self, forKey: .conversationIndexFailures) ?? []
        guard conversationIndexFailures.count <= 8,
              Set(conversationIndexFailures.map(\.website)).count == conversationIndexFailures.count
        else { throw BasstokTransportError.invalidResponse }
        guard ActivityPush.validReference(owner.accountID), ActivityPush.validReference(owner.memberID),
              items.count <= 100, Set(items.map(\.id)).count == items.count,
              Self.validCursor(nextCursor), items.allSatisfy({ $0.chat.map { chat in
                  chat.participants.contains { $0.member == owner } && chat.participants.count <= 256 &&
                      Set(chat.participants.map(\.member)).count == chat.participants.count
              } ?? true }) else { throw BasstokTransportError.invalidResponse }
    }
    func omittingUnavailableSources() -> Self {
        var page = self
        page.items.removeAll { !$0.target.isAvailableInRelease }
        page.conversationIndexFailures = []
        return page
    }

    static func validCursor(_ cursor: String?) -> Bool {
        cursor.map { !$0.isEmpty && $0.utf8.count <= 4096 && $0.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        } } ?? true
    }
}

struct MessagesFilingAttempt: Encodable, Equatable, Sendable {
    let owner: MemberIdentity
    let target: MessagesEntryTarget
    let folder: MessagesFolder
    let expectedRevision: UInt64
    let requestID: String
    var selection_label: String? = nil
    var source_url: String? = nil
    var conversation_index: XenForoConversationIndex? = nil
    var observe = false
    enum CodingKeys: String, CodingKey { case owner, target, folder, expectedRevision = "expected_revision", source_url, selection_label, observe, conversation_index }
    init(owner: MemberIdentity, target: MessagesEntryTarget, folder: MessagesFolder, expectedRevision: UInt64, requestID: String = UUID().uuidString.lowercased()) {
        self.owner = owner; self.target = target; self.folder = folder; self.expectedRevision = expectedRevision; self.requestID = requestID
    }
    func encode(to encoder: Encoder) throws {
        if case .xenforoConversation = target {
            guard source_url != nil, expectedRevision > 0 || conversation_index != nil else { throw BasstokTransportError.invalidResponse }
        } else {
            guard source_url == nil, selection_label == nil else { throw BasstokTransportError.invalidResponse }
        }
        if conversation_index != nil {
            guard case .xenforoConversation = target, source_url != nil else { throw BasstokTransportError.invalidResponse }
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(owner, forKey: .owner); try values.encode(target, forKey: .target)
        try values.encode(folder, forKey: .folder); try values.encode(expectedRevision, forKey: .expectedRevision)
        try values.encodeIfPresent(source_url, forKey: .source_url)
        try values.encodeIfPresent(conversation_index, forKey: .conversation_index)
        try values.encodeIfPresent(selection_label, forKey: .selection_label)
        if observe { try values.encode(true, forKey: .observe) }
    }
}

// One captured owner, whole Chat,
// revision and UUID survive an uncertain response without selecting newer work.
struct MessagesChatDeletionAttempt: Encodable, Equatable, Sendable {
    let owner: MemberIdentity
    let chat: ChatLocator
    let expectedRevision: UInt64
    let requestID: String
    enum CodingKeys: String, CodingKey { case owner, chat, expectedRevision = "expected_revision" }
    init(owner: MemberIdentity, chat: ChatLocator, expectedRevision: UInt64, requestID: String = UUID().uuidString.lowercased()) {
        self.owner = owner; self.chat = chat; self.expectedRevision = expectedRevision; self.requestID = requestID
    }
}

struct MessagesChatDeletionResult: Decodable, Equatable, Sendable {
    let owner: MemberIdentity
    let chat: ChatLocator
    let revision: UInt64
    init(from decoder: Decoder) throws {
        try filingKeys(decoder, required: ["owner", "chat", "revision"])
        let values = try decoder.container(keyedBy: FilingKey.self)
        owner = try values.decode(MemberIdentity.self, forKey: FilingKey(stringValue: "owner"))
        chat = try values.decode(ChatLocator.self, forKey: FilingKey(stringValue: "chat"))
        revision = try values.decode(UInt64.self, forKey: FilingKey(stringValue: "revision"))
        guard MessagesEntryTarget.chat(chat).isValid, revision >= 2 else { throw BasstokTransportError.invalidResponse }
    }
}

private enum MessagesMutationAttempt: Sendable {
    case filing(MessagesFilingAttempt)
    case permanentDeletion(MessagesChatDeletionAttempt)
    var target: MessagesEntryTarget {
        switch self { case .filing(let input): input.target; case .permanentDeletion(let input): .chat(input.chat) }
    }
}

// Record Basstok-owned community use with the same filing operation for native
// buttons and admitted website destinations. Capture authority before the Task.
@MainActor @discardableResult
func noteMessagesCommunityUse(_ target: MessagesEntryTarget, row: MessagesRootEntry? = nil, state: AppState,
                             admittedUnder fence: AppState.PresentationPublicationFence) -> Task<Void, Never>? {
    guard let target = target.community, let owner = state.currentMemberIdentity,
          state.canPublishPresentation(fence) else { return nil }
    let scope = state.personalPresentationScope
    return Task {
        _ = try? await state.withCurrentMemberSession(admittedUnder: fence) { api in
            guard scope == state.personalPresentationScope else { throw CancellationError() }
            let current: MessagesRootEntry
            if let row, row.target == target { current = row }
            else { current = try await api.messagesEntry(owner: owner, target: target) }
            // The parent lookup may suspend while the admitted access is retired.
            try Task.checkCancellation()
            guard scope == state.personalPresentationScope, state.currentMemberIdentity == owner,
                  state.canPublishPresentation(fence), state.isAuthenticated,
                  !state.accountPresentationUnavailable else { throw CancellationError() }
            var input = MessagesFilingAttempt(owner: owner, target: target, folder: current.folder, expectedRevision: current.revision)
            input.observe = true
            return try await api.fileMessagesEntry(input)
        }
    }
}


// Personal conversations and community shortcuts use the existing filing owner.
// Source discovery publishes independently so it never holds up native Inbox reads.
@MainActor @Observable
final class MessagesFilingPresentation {
    private struct Context: Equatable {
        let scope: PersonalPresentation.Scope
        let fence: AppState.PresentationPublicationFence
        let owner: MemberIdentity
        let tab: AppTab
        let connectionsRevision: Int
    }
    private struct Query: Equatable {
        let folder: MessagesFolder
        let query: String
    }
    private static let followingInbox = Query(folder: .inbox, query: "")
    private var context: Context?
    private var query: Query?
    private var generation = UUID()
    private var rows: [MessagesRootEntry] = []
    private var communityRows: [MessagesRootEntry] = []
    private var sourceRows: [MessagesRootEntry] = []
    private var sourceOperation: Task<Void, Never>?
    private var sourceReadID = UUID()
    private(set) var sourceNextCursor: String?
    private(set) var sourceFailures: [MessagesConversationIndexFailure] = []
    private(set) var sourceBusy = false
    private(set) var sourceFailed = false
    private(set) var sourceLoaded = false
    private(set) var sourceFailureVisible = false
    private var operation: Task<Void, Never>?
    private var reading = false
    private(set) var nextCursor: String?
    private(set) var busy = false
    private(set) var failed = false
    private(set) var loaded = false
    private(set) var discardedEarlier = false
    private(set) var retry: MessagesFilingAttempt?
    private var permanentRetry: (generation: UUID, input: MessagesChatDeletionAttempt)?
    var hasMutationRetry: Bool { retry != nil || permanentRetry?.generation == generation }
    private(set) var completedPermanentDeletion: MessagesChatDeletionAttempt?
    static let windowSize = 400

    static func canRetain(_ state: AppState) -> Bool {
        state.isAuthenticated && !state.phoneVerificationRequired && !state.accountPresentationUnavailable &&
            state.currentMemberIdentity != nil
    }
    static func allowed(_ state: AppState) -> Bool {
        canRetain(state) && (state.selectedTab == .messages || state.selectedTab == .communityMessages || state.selectedTab == .communities)
    }
    private func sameScope(_ context: Context, _ scope: PersonalPresentation.Scope) -> Bool {
        let retainsOrdinaryInbox = context.tab == .messages && query == Self.followingInbox
        return context.tab == .communities || retainsOrdinaryInbox ? context.scope.matchesAccountRead(scope) : context.scope == scope
    }
    private func canPresent(_ state: AppState, retainingCommunityTab: Bool = false) -> Bool {
        guard let context else { return false }
        return Self.canRetain(state) && (context.tab == state.selectedTab || retainingCommunityTab && context.tab == .communities) && sameScope(context, state.personalPresentationScope) &&
            context.owner == state.currentMemberIdentity && state.canPublishPresentation(context.fence)
    }
    private func current(_ state: AppState, _ generation: UUID) -> Bool {
        guard let context else { return false }
        return self.generation == generation && Self.allowed(state) && sameScope(context, state.personalPresentationScope) &&
            context.owner == state.currentMemberIdentity && context.tab == state.selectedTab &&
            context.connectionsRevision == state.websiteConnectionsRevision && state.canPublishPresentation(context.fence)
    }
    func chatPreview(_ id: ChatLocator, in state: AppState) -> Chat? {
        guard canPresent(state), !state.isChatUnavailable(id) else { return nil }
        return rows.first { $0.target == .chat(id) }?.chat
    }
    func items(in state: AppState, retainingCommunityTab: Bool = false) -> [MessagesRootEntry] {
        guard canPresent(state, retainingCommunityTab: retainingCommunityTab) else { return [] }
        let visible = rows.filter { row in
            guard row.chat.map({ !state.isChatUnavailable($0.id) }) ?? true else { return false }
            if context?.tab == .communities { return false }
            // Private cellular SMS and fax receipts belong to Phone. Keep
            // decoding an older server's shortcut DTO, never present/file it.
            return row.chat != nil
        }.sorted { left, right in
            if let first = left.chat, let second = right.chat, first.activityDate != second.activityDate {
                return Chat.mostRecentlyActive(first, second)
            }
            return left.target.key < right.target.key
        }
        guard context?.tab != .communities else {
            let allowed = communityRows.filter(\.target.isAvailableInRelease)
            if context?.connectionsRevision == state.websiteConnectionsRevision { return allowed }
            return allowed.filter { $0.group != nil }
        }
        guard LinkedWebsiteAvailability.enabled else { return visible }
        // Keep source order and exact subjects. Owner observation/connection time
        // is not remote activity, and matching people never merge Conversations.
        guard context?.connectionsRevision == state.websiteConnectionsRevision else { return visible }
        let known = rows.filter { if case .xenforoConversation = $0.target { true } else { false } }
        let knownTargets = Set(rows.map(\.id))
        let enriched = known.map { row in
            guard let source = sourceRows.first(where: { $0.id == row.id && $0.website == row.website && $0.sourceURL == row.sourceURL }) else { return row }
            var result = row
            result.conversationIndex = source.conversationIndex
            result.conversation = source.conversation
            result.unread = source.unread
            return result
        }
        return visible + enriched + sourceRows.filter { !knownTargets.contains($0.id) }
    }
    func matchesQuery(folder: MessagesFolder, query: String) -> Bool {
        self.query == Query(folder: folder, query: query)
    }
    func hasSuccessfulRead(in state: AppState) -> Bool {
        loaded && canPresent(state, retainingCommunityTab: true)
    }
    func hasFailure(in state: AppState, folder: MessagesFolder, query: String,
                    retainingCommunityTab: Bool = false) -> Bool {
        failed && matchesQuery(folder: folder, query: query) &&
            canPresent(state, retainingCommunityTab: retainingCommunityTab) &&
            context?.connectionsRevision == state.websiteConnectionsRevision
    }
    func hasResolvedSources(in state: AppState) -> Bool {
        canPresent(state) && context?.connectionsRevision == state.websiteConnectionsRevision &&
            sourceLoaded && !sourceUnavailable && !hasMoreSources
    }
    func nativeFollowingRows(in state: AppState) -> [MessagesRootEntry]? {
        guard canPresent(state, retainingCommunityTab: true), context?.tab == .communities,
              query == Self.followingInbox, loaded, !busy || reading else { return nil }
        return communityRows.filter { $0.group != nil }
    }
    func restoreNativeFollowingRows(_ saved: [MessagesRootEntry], in state: AppState) {
        guard Self.canRetain(state), let owner = state.currentMemberIdentity else { return }
        clear()
        context = Context(scope: state.personalPresentationScope, fence: state.presentationPublicationFence(),
                          owner: owner, tab: .communities, connectionsRevision: state.websiteConnectionsRevision)
        query = Self.followingInbox
        communityRows = saved
        loaded = true
    }
    func discardSourcePresentation(for website: LinkedWebsite) {
        sourceRows.removeAll { $0.website?.id == website.id && $0.website?.generation == website.generation }
    }
    private func reconcileOtherFiling(_ filing: MessagesEntryFiling, in state: AppState) {
        guard let context, context.tab == .messages, context.owner == state.currentMemberIdentity,
              sameScope(context, state.personalPresentationScope), state.canPublishPresentation(context.fence) else { return }
        suspendReads()
        rows.removeAll { $0.target == filing.target }
        sourceRows.removeAll { $0.target == filing.target }
        // Restoration can introduce a previously unknown Inbox entry. The next
        // authorized GET resolves its actual presentation (and empty proof).
        if filing.folder == .inbox { loaded = false; sourceLoaded = false }
    }
    var hasMore: Bool { nextCursor != nil }
    var hasMoreSources: Bool { sourceNextCursor != nil }
    var sourceUnavailable: Bool { sourceFailed || !sourceFailures.isEmpty }
    private func suspendSourceReads() {
        sourceReadID = UUID(); sourceOperation?.cancel(); sourceOperation = nil; sourceBusy = false
    }
    func suspendReads() {
        suspendSourceReads()
        guard reading else { return }
        generation = UUID(); operation?.cancel(); operation = nil
        reading = false; busy = false
    }
    private func clearRows() {
        generation = UUID(); operation?.cancel(); operation = nil; query = nil
        suspendSourceReads()
        sourceRows = []; sourceNextCursor = nil; sourceFailures = []; sourceFailed = false; sourceLoaded = false; sourceFailureVisible = false
        rows = []; communityRows = []; nextCursor = nil; retry = nil; loaded = false; busy = false; reading = false; failed = false; discardedEarlier = false
    }
    func clear() {
        clearRows(); context = nil
    }
    private func rejectCurrentQuery() {
        // Denial retires every row and read/mutation attempt immediately. Keep
        // only the rejected query identity so the current view can offer Retry,
        // without showing this failure under a different owner or folder.
        let rejected = query
        clearRows(); query = rejected; failed = true
    }
    func websiteEntryDismissed(admittedUnder scope: PersonalPresentation.Scope, state: AppState,
                               folder: MessagesFolder, query: String) async {
        let attempt = generation
        guard scope == state.personalPresentationScope, current(state, attempt), !Task.isCancelled else { return }
        // Let an existing read or filing mutation finish. Connecting must not
        // cancel a filing write or lose its refresh to the busy guard.
        while busy, let operation {
            await operation.value
            guard !Task.isCancelled, current(state, attempt) else { return }
        }
        await load(state: state, folder: folder, query: query)
    }
    private func prepare(state: AppState, folder: MessagesFolder, query: String) -> Context? {
        guard Self.allowed(state), let owner = state.currentMemberIdentity else {
            if !Self.canRetain(state) { clear() } else { suspendReads() }
            return nil
        }
        let expected = Context(scope: state.personalPresentationScope, fence: state.presentationPublicationFence(),
            owner: owner, tab: state.selectedTab, connectionsRevision: state.websiteConnectionsRevision)
        if let previous = context, sameScope(previous, expected.scope), previous.fence.generation == expected.fence.generation,
           previous.owner == expected.owner, previous.tab == expected.tab, previous.connectionsRevision == expected.connectionsRevision {
            // The same account read may gain public Account metadata, but the
            // retained authorization and source generation have not changed.
            context = expected
        } else if context != expected {
            // A connection change retires source reads and rows immediately,
            // while same-owner native Inbox content stays visible during refresh.
            let retained = context.map { old in
                sameScope(old, expected.scope) && state.canPublishPresentation(old.fence) &&
                    old.owner == expected.owner && old.tab == expected.tab &&
                    self.query == Query(folder: folder, query: query)
            } == true
            let nativeRows = retained ? rows.filter { $0.website == nil } : []
            let retainedCommunities = retained ? communityRows.filter {
                context?.connectionsRevision == expected.connectionsRevision || $0.group != nil
            } : []
            let nativeLoaded = retained && loaded
            clear(); context = expected; rows = nativeRows; communityRows = retainedCommunities; loaded = nativeLoaded
            self.query = Query(folder: folder, query: query)
        }
        let lookup = Query(folder: folder, query: query)
        if self.query != lookup { clearRows(); self.query = lookup }
        return expected
    }

    func load(state: AppState, folder: MessagesFolder, query: String, more: Bool = false,
              explicitlyRequested: Bool = true) async {
        guard !Task.isCancelled else { return }
        guard let expected = prepare(state: state, folder: folder, query: query) else { return }
        guard !busy, !more || hasMore else { return }
        let cursor = more ? nextCursor : nil
        let attempt = generation
        if !more { discardedEarlier = false }
        busy = true; reading = true; failed = false
        let task = Task {
            defer { if generation == attempt { busy = false; reading = false; operation = nil } }
            do {
                if !query.isEmpty && !more { try await Task.sleep(for: .milliseconds(250)) }
                let following = expected.tab == .communities
                let page = try await readEntries(state: state, context: expected, attempt: attempt,
                    folder: folder, query: query, cursor: cursor, section: following ? .communities : .messages,
                    limit: following ? 100 : 50)
                guard !Task.isCancelled, current(state, attempt) else { return }
                if following {
                    guard page.nextCursor == nil else { throw BasstokTransportError.invalidResponse }
                    communityRows = page.items
                } else {
                    state.admitMessagesRows(page.items, under: expected.fence)
                    var updated = more ? rows : []
                    for row in page.items {
                        if let index = updated.firstIndex(where: { $0.id == row.id }) { updated[index] = row }
                        else { updated.append(row) }
                    }
                    if updated.count > Self.windowSize {
                        updated.removeFirst(updated.count - Self.windowSize)
                        discardedEarlier = true
                    }
                    rows = updated
                }
                nextCursor = page.nextCursor; loaded = true
                if let pending = retry, let latest = page.items.first(where: { $0.target == pending.target }),
                   latest.revision != pending.expectedRevision { retry = nil }
            } catch {
                guard !Task.isCancelled, current(state, attempt) else { return }
                if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                    if expected.tab == .messages, self !== state.personalPresentation.messagesInbox {
                        state.personalPresentation.messagesInbox.clear()
                    }
                    rejectCurrentQuery()
                }
                else { failed = shouldPresentReadRefreshFailure(error, hasSavedData: loaded, explicitlyRequested: explicitlyRequested) }
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    // Independent bounded source GET, with its own cancellation and continuation.
    // Native rows remain usable while a source is slow or unavailable. A filing
    // mutation retires this read before removing a discovered row.
    func loadSources(state: AppState, folder: MessagesFolder, query: String, more: Bool = false,
                     retry failure: MessagesConversationIndexFailure? = nil, explicitlyRequested: Bool = true) async {
        guard LinkedWebsiteAvailability.enabled, !Task.isCancelled,
              let expected = prepare(state: state, folder: folder, query: query),
              expected.tab == .messages, folder == .inbox,
              (!busy || reading), !sourceBusy, !more || sourceNextCursor != nil else { return }
        let attempt = generation
        let readID = UUID(); sourceReadID = readID
        let cursor = failure?.cursor ?? (more ? sourceNextCursor : nil)
        sourceBusy = true
        let task = Task {
            defer { if sourceReadID == readID { sourceBusy = false; sourceOperation = nil } }
            do {
                if !query.isEmpty && !more && failure == nil { try await Task.sleep(for: .milliseconds(250)) }
                let page = try await readEntries(state: state, context: expected, attempt: attempt,
                    folder: folder, query: query, cursor: cursor, section: .xenforoConversations)
                guard !Task.isCancelled, current(state, attempt), sourceReadID == readID else { return }
                let hadSavedRows = !sourceRows.isEmpty
                var updated = more || failure != nil ? sourceRows : sourceRows.filter { row in
                    guard case .xenforoConversation(let target) = row.target else { return false }
                    return page.conversationIndexFailures.contains { $0.linkID == target.link_id && $0.generation == target.generation }
                }
                for row in page.items {
                    guard case .xenforoConversation = row.target else { throw BasstokTransportError.invalidResponse }
                    if let index = updated.firstIndex(where: { $0.id == row.id }) { updated[index] = row }
                    else { updated.append(row) }
                }
                if updated.count > Self.windowSize { updated.removeFirst(updated.count - Self.windowSize); discardedEarlier = true }
                sourceRows = updated
                if more || failure != nil {
                    if let failure { sourceFailures.removeAll { $0 == failure } }
                    sourceFailures.append(contentsOf: page.conversationIndexFailures.filter { incoming in
                        !sourceFailures.contains(where: { $0.id == incoming.id })
                    })
                } else { sourceFailures = page.conversationIndexFailures }
                if failure == nil || page.nextCursor != nil { sourceNextCursor = page.nextCursor }
                sourceFailureVisible = !sourceFailures.isEmpty && (explicitlyRequested || !hadSavedRows)
                sourceLoaded = true; sourceFailed = false
            } catch {
                guard !Task.isCancelled, current(state, attempt), sourceReadID == readID else { return }
                if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                    sourceRows = []; sourceNextCursor = nil; sourceFailures = []; sourceLoaded = false
                }
                sourceFailed = true
                sourceFailureVisible = shouldPresentReadRefreshFailure(error, hasSavedData: !sourceRows.isEmpty, explicitlyRequested: explicitlyRequested)
            }
        }
        sourceOperation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    // Engine keeps read publication
    // under its Account/Member fences. Only their explicit busy rejection may
    // repeat this identical GET, within one deadline and the captured scope.
    private func readEntries(state: AppState, context: Context, attempt: UUID, folder: MessagesFolder,
                             query: String, cursor: String? = nil,
                             section: MessagesSection, limit: Int = 50) async throws -> MessagesEntryPage {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        var retries = 0
        while true {
            guard !Task.isCancelled, current(state, attempt) else {
                throw CancellationError()
            }
            do {
                return try await state.withCurrentMemberSession(admittedUnder: context.fence) {
                    let remaining = ContinuousClock.now.duration(to: deadline).components
                    let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                    guard timeout > 0 else { throw URLError(.timedOut) }
                    return try await $0.messagesEntries(owner: context.owner, folder: folder, query: query,
                        cursor: cursor, section: section, limit: limit, timeout: timeout)
                }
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
    }
    func file(_ targets: Set<MessagesEntryTarget>, into folder: MessagesFolder, state: AppState) {
        guard !busy, current(state, generation), let context else { return }
        // Reject the entire requested selection before preparing any PUT, even
        // when the service target is outside the current bounded row window.
        guard targets.allSatisfy(\.isAvailableInRelease),
              folder != .trash || targets.allSatisfy(\.canDeleteFromMessages) else {
            retry = nil; failed = true
            return
        }
        let attempts = items(in: state).filter { targets.contains($0.id) }.map { row in
            var input = MessagesFilingAttempt(owner: context.owner, target: row.target, folder: folder, expectedRevision: row.revision)
            input.source_url = row.sourceURL
            input.conversation_index = row.conversationIndex
            input.selection_label = row.selectionLabel
            return input
        }
        mutate(attempts.map(MessagesMutationAttempt.filing), state: state)
    }
    func permanentlyDelete(_ target: MessagesEntryTarget, state: AppState) {
        guard !busy, current(state, generation), let context, query?.folder == .trash,
              case .chat(let chat) = target,
              let row = items(in: state).first(where: { $0.target == target }), row.canPermanentlyDelete else { return }
        mutate([.permanentDeletion(.init(owner: context.owner, chat: chat, expectedRevision: row.revision))], state: state)
    }
    func retryMutation(state: AppState) {
        guard !busy else { return }
        if let permanentRetry, permanentRetry.generation == generation {
            mutate([.permanentDeletion(permanentRetry.input)], state: state)
        } else if let retry { mutate([.filing(retry)], state: state) }
    }
    private func mutate(_ attempts: [MessagesMutationAttempt], state: AppState) {
        guard !attempts.isEmpty, current(state, generation), let context else { return }
        let attempt = generation
        suspendSourceReads()
        busy = true; failed = false
        operation = Task {
            defer {
                if generation == attempt {
                    busy = false
                }
            }
            for input in attempts {
                guard !Task.isCancelled, current(state, attempt) else { return }
                let saved = rows
                let savedCommunities = communityRows
                let savedSources = sourceRows
                rows.removeAll { $0.id == input.target }
                communityRows.removeAll { $0.id == input.target }
                sourceRows.removeAll { $0.id == input.target }
                do {
                    // Read publication
                    // shares Engine admission with this local preference write.
                    // Only an explicit retryable busy response may repeat the
                    // identical conditional/idempotent request; lost outcomes,
                    // revision conflicts and source sends never enter this loop.
                    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
                    var retries = 0
                    while true {
                        guard !Task.isCancelled, current(state, attempt) else { return }
                        do {
                            let remaining = ContinuousClock.now.duration(to: deadline).components
                            let timeout = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                            guard timeout > 0 else { throw URLError(.timedOut) }
                            switch input {
                            case .filing(let filing):
                                let receipt = try await state.withCurrentMemberSession(admittedUnder: context.fence) {
                                    try await $0.fileMessagesEntry(filing, timeout: timeout)
                                }
                                let inbox = state.personalPresentation.messagesInbox
                                if context.tab == .messages, self !== inbox, state.canPublishPresentation(context.fence),
                                   sameScope(context, state.personalPresentationScope) {
                                    inbox.reconcileOtherFiling(receipt, in: state)
                                }
                            case .permanentDeletion(let deletion):
                                _ = try await state.permanentlyDeleteMessagesChat(deletion, admittedUnder: context.fence, timeout: timeout)
                                if generation == attempt { retry = nil; permanentRetry = nil }
                                // The purge retires this mutation's read scope.
                                // Its verified completion lets the view load
                                // after the existing scope-retirement lifecycle.
                                completedPermanentDeletion = deletion
                                return
                            }
                            break
                        } catch let error as BasstokAPIError {
                            guard !Task.isCancelled, current(state, attempt) else { return }
                            let delay = error.retryAfter ?? 1
                            guard error.status == 409, error.code == "update_in_progress", error.retryable, retries < 2,
                                  delay.isFinite, delay > 0, delay <= 1 else { throw error }
                            let pause = Duration.milliseconds(Int64((delay * 1000).rounded(.up)))
                            guard ContinuousClock.now.advanced(by: pause) < deadline else { throw error }
                            retries += 1
                            try await Task.sleep(for: pause)
                        }
                    }
                    guard !Task.isCancelled, current(state, attempt) else { return }
                    retry = nil; permanentRetry = nil
                } catch {
                    guard !Task.isCancelled, current(state, attempt) else { return }
                    if let error = error as? BasstokAPIError, [401, 403, 404].contains(error.status) {
                        if context.tab == .messages, self !== state.personalPresentation.messagesInbox {
                            state.personalPresentation.messagesInbox.clear()
                        }
                        rejectCurrentQuery()
                    }
                    else {
                        rows = saved; communityRows = savedCommunities; sourceRows = savedSources; failed = true
                        switch input {
                        case .filing(let filing): retry = filing; permanentRetry = nil
                        case .permanentDeletion(let deletion): retry = nil; permanentRetry = (attempt, deletion)
                        }
                    }
                    return
                }
            }
        }
    }
}
