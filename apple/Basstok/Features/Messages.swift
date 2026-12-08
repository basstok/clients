import AVFoundation
import Combine
import Contacts
import Foundation
import Observation
import PhotosUI
import SwiftUI
import UIKit

private func faxStatusText(_ status: MessageFax.Status) -> String {
    switch status {
    case .received: localized("Received")
    case .unconfirmed: localized("Delivery unconfirmed. Check with the recipient before sending another fax.")
    case .delivered: localized("Delivered")
    case .failed: localized("Delivery failed")
    }
}








import UniformTypeIdentifiers

func shouldAnnounceTyping(previous: Bool, current: Bool) -> Bool {
    !previous && current
}

func canPresentMessageComposer(
    authenticated: Bool,
    chatExists: Bool,
    unavailable: Bool
) -> Bool {
    authenticated && chatExists && !unavailable
}


private struct MessageSearchTaskIdentity: Equatable {
    let scope: MessageReadScope
    let query: String
    var chatID: ChatLocator? = nil
}

@MainActor @Observable
final class MessageHistorySearch {
    private var results: [MessageSearchHit] = []
    private var readScope: MessageReadScope?
    private var identity: MessageSearchTaskIdentity?
    private(set) var nextCursor: String?
    private(set) var busy = false
    private(set) var failed = false
    private var generation = UUID()

    func cancel() { generation = UUID(); busy = false }

    func clear() { cancel(); results = []; readScope = nil; identity = nil; nextCursor = nil; failed = false }

    func hits(in scope: MessageReadScope) -> [MessageSearchHit] { scope == readScope ? results : [] }

    func load(state: AppState, query: String, cursor: String? = nil, chatID: ChatLocator? = nil) async {
        let scope = MessageReadScope(state: state)
        let context = MessageSearchTaskIdentity(scope: scope, query: query, chatID: chatID)
        var requestCursor = identity == context ? cursor : nil
        let attempt = UUID()
        generation = attempt
        failed = false
        var replacingWindow = requestCursor == nil
        if identity != context { results = []; nextCursor = nil }
        readScope = scope
        identity = context
        guard !query.isEmpty else { busy = false; return }
        busy = true
        defer { if generation == attempt { busy = false } }
        do {
            if requestCursor == nil { try await Task.sleep(for: .milliseconds(300)) }
            var restartedContinuation = false
            while true {
                guard !Task.isCancelled, scope == MessageReadScope(state: state), generation == attempt else { return }
                let page: MessageSearchPage
                do {
                    page = try await state.searchMessageHistory(query, cursor: requestCursor, chatID: chatID)
                } catch let error as BasstokAPIError where requestCursor != nil && !restartedContinuation &&
                    ((error.status == 409 && error.code == "conflict") ||
                     (error.status == 400 && error.code == "invalid_request")) {
                    guard !Task.isCancelled, scope == MessageReadScope(state: state), generation == attempt else { return }
                    requestCursor = nil
                    replacingWindow = true
                    restartedContinuation = true
                    continue
                }
                guard !Task.isCancelled, scope == MessageReadScope(state: state), generation == attempt else { return }
                if replacingWindow { results = []; replacingWindow = false }
                for hit in page.items where !results.contains(where: { $0.id == hit.id }) {
                    results.append(hit)
                }
                if results.count > 500 { results.removeFirst(results.count - 500) }
                nextCursor = page.nextCursor
                guard page.items.isEmpty, let continuation = page.nextCursor else { return }
                requestCursor = continuation
                await Task.yield()
            }
        } catch {
            if !Task.isCancelled, scope == MessageReadScope(state: state), generation == attempt { failed = true }
        }
    }
}

struct MessagesView: View {
    @Binding var path: NavigationPath
    @Binding var expandedSelection: ChatDestination?
    @Binding var websiteRouteDepth: Int?
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showsNewMessage = false
    @State private var expandedPrivateSelection: PrivateMessagingInboxRow?
    @State private var expandedGroupSelection: PrivateMessagesGroupDestination?
    @State private var initialMessageRecipient = ""
    @State private var tabReturnRevision: Int?

    var body: some View {
        Group {
            if usesExpandedLayout {
                ExpandedMessagesView(selection: $expandedSelection, privateSelection: $expandedPrivateSelection,
                    groupSelection: $expandedGroupSelection, path: Binding(
                    get: { websiteRouteDepth == nil ? NavigationPath() : path },
                    set: {
                        // Expanded Chat selection uses the detail column. A
                        // native website value push owns this existing stack.
                        if websiteRouteDepth == nil, !$0.isEmpty { websiteRouteDepth = $0.count }
                        path = $0
                    }), newMessage: beginMessage)
            } else {
                compactView
            }
        }
        .environment(\.isNewMessagePresented, showsNewMessage)
        .sheet(isPresented: $showsNewMessage, onDismiss: { initialMessageRecipient = "" }) {
            NewMessageView(initialRecipient: initialMessageRecipient, didCreate: { chat in
                showsNewMessage = false
                let destination = ChatDestination(chatID: chat.id, messageID: nil)
                if usesExpandedLayout { expandedSelection = destination }
                else { path.append(destination) }
            }, didCreateGroup: { selection, draft in
                state.personalPresentation.privateDraft(for: selection.id, in: state).wrappedValue = draft
                showsNewMessage = false
                if usesExpandedLayout {
                    expandedSelection = nil
                    expandedPrivateSelection = nil
                    expandedGroupSelection = selection
                } else {
                    path.append(selection)
                }
            })
        }
        .onChange(of: usesExpandedLayout) { _, isExpanded in
            guard !isExpanded, websiteRouteDepth == nil else { return }
            path = NavigationPath([MessagesFolder.inbox])
            if let expandedGroupSelection { path.append(expandedGroupSelection) }
            else if let expandedPrivateSelection { path.append(expandedPrivateSelection) }
            else if let expandedSelection { path.append(expandedSelection) }
        }
        .onChange(of: state.messagesNavigationRevision) {
            // Only deliberate personal-tab activation changes this revision.
            // Exact notification/deep-link routing keeps its captured destination.
            guard state.selectedTab == .messages else { return }
            let replay = state.primaryDestinationWasReselected && !usesExpandedLayout &&
                path == NavigationPath([MessagesFolder.inbox])
            tabReturnRevision = replay ? state.messagesNavigationRevision : nil
            withAnimation { path = replay ? NavigationPath() : NavigationPath([MessagesFolder.inbox]) }
            expandedSelection = nil
            expandedPrivateSelection = nil
            expandedGroupSelection = nil
            websiteRouteDepth = nil
        }
        .onChange(of: state.sessionAuthorizationContextID) {
            showsNewMessage = false
            initialMessageRecipient = ""
            expandedPrivateSelection = nil
            expandedGroupSelection = nil
            tabReturnRevision = nil
        }
        .onChange(of: state.requestedMessageContact, initial: true) { _, contact in
            guard let contact, state.selectedTab == .messages, state.isAuthenticated, !state.phoneVerificationRequired else { return }
            state.requestedMessageContact = nil
            guard !showsNewMessage else { return }
            initialMessageRecipient = contact.address
            beginMessage()
        }
    }

    private var usesExpandedLayout: Bool {
        horizontalSizeClass == .regular
    }

    private var compactView: some View {
        NavigationStack(path: $path) {
            ChatList(
                selection: .constant(nil),
                newMessage: beginMessage,
                open: { path.append($0) },
                openPrivate: { path.append($0) },
                openGroup: { path.append($0) },
                openFolder: { path = NavigationPath([$0]) },
                openWebsite: { path.append($0) },
                websiteEntered: { context in
                    guard context.permitsPublication(in: state), !path.isEmpty, websiteRouteDepth == nil else { return }
                    // Register only the admitted website suffix. Root owns its
                    // removal on tab/scope loss and preserves any Chat prefix.
                    websiteRouteDepth = path.count
                },
                compactReadOwner: {
                    if !path.isEmpty { return .child }
                    return tabReturnRevision == nil ? .parent : .returningToChild
                }
            )
            .background(NativeTabReturnOnAppearance {
                guard let revision = tabReturnRevision else { return }
                tabReturnRevision = nil
                guard revision == state.messagesNavigationRevision, state.selectedTab == .messages,
                      state.isAuthenticated, !state.accountPresentationUnavailable, path.isEmpty else { return }
                withAnimation { path = NavigationPath([MessagesFolder.inbox]) }
            })
            .navigationDestination(for: ChatDestination.self) { destination in
                ChatDetailView(destination: destination)
                    .onAppear { expandedPrivateSelection = nil; expandedGroupSelection = nil; expandedSelection = destination }
            }
            .navigationDestination(for: PrivateMessagingInboxRow.self) { row in
                PrivateMessagesDetail(row: row, text: state.personalPresentation.privateDraft(for: row, in: state))
                    .onAppear { expandedSelection = nil; expandedGroupSelection = nil; expandedPrivateSelection = row }
            }
            .navigationDestination(for: PrivateMessagesGroupDestination.self) { group in
                PrivateMessagesGroupDetail(destination: group,
                    text: state.personalPresentation.privateDraft(for: group.id, in: state))
                    .onAppear { expandedSelection = nil; expandedPrivateSelection = nil; expandedGroupSelection = group }
            }
            .navigationDestination(for: WebsiteNotificationRoute.self) { route in
                WebsiteNotificationDestination(route: route)
            }

        }
    }

    private func beginMessage() {
        guard state.isAuthenticated else {
            state.showsAuthentication = true
            return
        }
        showsNewMessage = true
    }

}


struct ChatList: View {
    @Binding var selection: ChatDestination?
    let newMessage: () -> Void
    let open: (ChatDestination) -> Void
    var openPrivate: ((PrivateMessagingInboxRow) -> Void)? = nil
    var selectedPrivate: String?
    var openGroup: ((PrivateMessagesGroupDestination) -> Void)? = nil
    var selectedGroup: PrivateMessagingRoomLocator? = nil
    var inboxDefaultChanged: ((ChatLocator?) -> Void)? = nil
    var openFolder: ((MessagesFolder) -> Void)?
    var openWebsite: (WebsiteReaderEntryRoute) -> Void = { _ in }
    var websiteEntered: (WebsiteReaderContext) -> Void = { _ in }
    var compactReadOwner: (() -> MessagesCompactReadOwner)? = nil
    var chatID: ChatLocator? = nil
    @Environment(AppState.self) private var state
    @State private var search = ""
    @State private var historySearch = MessageHistorySearch()
    @State private var showsWebsiteEntry = false
    @State private var websiteEntryScope: PersonalPresentation.Scope?
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var readScope: MessageReadScope { MessageReadScope(state: state) }

    private func retainedWebsiteReader(for route: WebsiteReaderEntryRoute) -> WebsiteReaderOwner {
        if case .xenforoConversation(let target) = route.target {
            return state.retainedWebsiteConversationReader(link: route.link, context: route.context, conversation: target.conversation)
        }
        return state.retainedWebsiteReader(link: route.link, context: route.context)
    }

    private func retainWebsiteReader(_ owner: WebsiteReaderOwner, for route: WebsiteReaderEntryRoute) {
        if case .xenforoConversation(let target) = route.target {
            state.retainWebsiteConversationReader(owner, conversation: target.conversation)
        } else { state.retainWebsiteReader(owner) }
    }

    var body: some View {
        Group {
            if !state.isAuthenticated {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Your messages"), systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text(localized("Recover your account in Settings to open your messages."))
                } actions: {
                    Button(localized("Settings")) { state.showsAccount = true }
                }
            } else if let chatID {
                searchList(chatID)
            } else {
                MessagesRootList(originatingTab: state.isCommunityContext ? .communityMessages : .messages, newMessage: newMessage, open: open,
                    openPrivate: openPrivate, selectedPrivate: selectedPrivate, openGroup: openGroup, selectedGroup: selectedGroup,
                    selectedChat: selection?.chatID,
                    inboxDefaultChanged: inboxDefaultChanged, openFolder: openFolder, openWebsite: openWebsite, websiteEntryScope: websiteEntryScope, connectWebsite: {
                    websiteEntryScope = state.personalPresentationScope
                    showsWebsiteEntry = true
                }, createGroup: beginGroupCreation, compactReadOwner: compactReadOwner)
            }
        }
        .navigationDestination(for: WebsiteReaderEntryRoute.self) { route in
            LinkedWebsiteReaderView(link: route.link, initialURL: route.initialURL,
                admittedScope: route.context.scope,
                owner: retainedWebsiteReader(for: route), expectedResource: route.resource,
                admittedEntry: { admitted in
                    guard admitted == route.context, admitted.permitsPublication(in: state) else { return }
                    noteMessagesCommunityUse(route.target, state: state, admittedUnder: admitted.fence)
                }, retainOwner: { retainWebsiteReader($0, for: route) })
                .onAppear { websiteEntered(route.context) }
        }
        .sheet(isPresented: $showsWebsiteEntry, onDismiss: { websiteEntryScope = nil }) {
            NavigationStack {
                if let websiteEntryScope, websiteEntryScope == state.personalPresentationScope {
                    LinkedWebsiteEntryView(admittedScope: websiteEntryScope, close: { showsWebsiteEntry = false })
                }
            }
        }
        .toolbar {
            if chatID == nil, state.selectedTab == .communityMessages {
                ToolbarItem(placement: .topBarLeading) {
                    DestinationBackButton(destination: .home, title: state.connection?.account?.name ?? localized("News"))
                }
            }
        }
        .onChange(of: state.personalPresentationScope) { reset() }
        .onChange(of: state.selectedTab) { reset() }
        .onDisappear { historySearch.cancel() }
    }

    private func searchList(_ chatID: ChatLocator) -> some View {
        List {
            ForEach(historySearch.hits(in: readScope).filter { !state.isChatUnavailable($0.id.chatID) }) { hit in
                Button { open(hit.id) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let date = hit.createdAt?.basstokDate {
                            Text(date.basstokRelativeText).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: hit.excerpt).font(.subheadline).lineLimit(2)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("message-search-" + hit.messageID)
            }
            if historySearch.busy { ProgressView().accessibilityLabel(localized("Searching")) }
            else if historySearch.failed {
                Button(localized("Try again")) { Task { await historySearch.load(state: state, query: query, chatID: chatID) } }
            } else if let cursor = historySearch.nextCursor {
                Button(localized("Load more")) { Task { await historySearch.load(state: state, query: query, cursor: cursor, chatID: chatID) } }
            }
        }
        .listStyle(.plain)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: localized("Search this chat"))
        .overlay {
            if query.isEmpty { EmptyCollectionView(title: localized("Search this chat"), systemImage: "magnifyingglass") }
            else if historySearch.hits(in: readScope).isEmpty && historySearch.nextCursor == nil && !historySearch.busy && !historySearch.failed {
                ContentUnavailableView.search(text: search)
            }
        }
        .task(id: MessageSearchTaskIdentity(scope: readScope, query: query, chatID: chatID)) {
            await historySearch.load(state: state, query: query, chatID: chatID)
        }
        .refreshable { await historySearch.load(state: state, query: query, chatID: chatID) }
        .onChange(of: search) { search = String(search.prefix(128)) }
    }

    private func reset() {
        showsWebsiteEntry = false; websiteEntryScope = nil
        search = ""; historySearch.clear()
    }

    private func beginGroupCreation() {
        let scope = state.personalPresentationScope
        Task {
            guard scope == state.personalPresentationScope else { return }
            await state.beginCreation(destination: .community)
        }
    }
}
private struct ChatSearchView: View {
    @Environment(AppState.self) private var state
    let chatID: ChatLocator
    @State private var destination: ChatDestination?

    var body: some View {
        Group {
            if state.isChatUnavailable(chatID) || !state.isAuthenticated {
                ContentUnavailableView(localized("Chat unavailable"), systemImage: "lock")
            } else {
                ChatList(selection: .constant(nil), newMessage: {}, open: { destination = $0 }, chatID: chatID)
            }
        }
        .navigationTitle(localized("Search this chat"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $destination) { target in
            ChatDetailView(destination: target)
        }
        .onChange(of: state.sessionAuthorizationContextID) { destination = nil }
    }
}

// Use current presentation facts, never title parsing.
func chatRowTitleFont(for chat: Chat, currentMember: MemberIdentity?, ownDisplayName: String?,
                      hasVerifiedPhone: Bool) -> Font {
    if chat.isOwnChat(currentMember: currentMember), chat.title?.nilIfEmpty == nil,
       ownDisplayName == nil, hasVerifiedPhone { return .body }
    return .headline
}

// The familiar Messages row geometry; native and external identities stay typed.
struct ConversationRowLayout<Avatar: View, Preview: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var titleFont: Font = .headline
    var titleIdentifier = ""
    let date: Date?
    var showsDisclosure = false
    var selected = false
    var unread: Bool? = nil
    let attribution: String?
    @ViewBuilder let avatar: () -> Avatar
    @ViewBuilder let preview: () -> Preview

    private var heading: some View {
        Text(verbatim: title).font(titleFont).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .accessibilityIdentifier(titleIdentifier)
    }
    private var timestamp: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let date {
                Text(date.basstokRelativeText).font(.subheadline)
                    .foregroundStyle(selected ? .primary : .secondary)
            }
            if showsDisclosure {
                InboxDisclosureMark()
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Circle().fill(.blue).frame(width: 8, height: 8).opacity(unread == true ? 1 : 0)
                    .accessibilityLabel("Unread").accessibilityHidden(unread != true)
                avatar()
            }
            VStack(alignment: .leading, spacing: 4) {
                if dynamicTypeSize.isAccessibilitySize { heading }
                else {
                    HStack(alignment: .firstTextBaseline) { heading; Spacer(minLength: 8); timestamp }
                }
                preview().foregroundStyle(selected ? .primary : .secondary).lineLimit(2)
                if let attribution { Text(verbatim: attribution).font(.caption).foregroundStyle(selected ? .primary : .secondary).lineLimit(1) }
                if dynamicTypeSize.isAccessibilitySize { timestamp }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).contentShape(Rectangle())
    }
}

struct ChatRow: View {
    @Environment(AppState.self) private var state
    let chat: Chat
    let selected: Bool
    var showsDisclosure = false
    private var preview: Message? { chat.latestMessage }
    private var titleFont: Font {
        chatRowTitleFont(for: chat, currentMember: state.currentMemberIdentity,
            ownDisplayName: state.ownDisplayName, hasVerifiedPhone: state.verifiedPhoneNumber != nil)
    }
    private var assetSource: MessageAssetSource? {
        guard let preview, !state.pendingMutationIDs.contains(preview.id) else { return nil }
        return MessageAssetSource(chatID: chat.id, messageID: preview.id)
    }

    @ViewBuilder private var previewLabel: some View {
        if let presentation = preview?.attachmentPreview(in: state.assetsForOwner(chat.ownerAccountID, messageSource: assetSource)) {
            HStack(spacing: 4) {
                Image(systemName: presentation.symbol).imageScale(.small)
                Text(presentation.text)
            }.font(.subheadline)
        } else {
            Text(verbatim: preview?.previewText.nilIfEmpty ?? localized("No messages yet"))
        }
    }

    var body: some View {
        ConversationRowLayout(title: state.chatTitle(chat), titleFont: titleFont,
            titleIdentifier: "chat-row-title-" + chat.chatID, date: chat.activityDate,
            showsDisclosure: showsDisclosure, selected: selected,
            attribution: (preview?.attribution ?? chat.attribution).map { localized("via {0}", $0) }) {
            if chat.form.isLive {
                MemberAvatar(name: state.chatTitle(chat),
                             memberID: state.localMemberID(chat.profileMember(currentMember: state.currentMemberIdentity)), size: AvatarLayout.listSize)
            } else {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    .frame(width: AvatarLayout.listSize, height: AvatarLayout.listSize).accessibilityHidden(true)
            }
        } preview: { previewLabel }
        .environment(\.assetOwnerAccountID, chat.ownerAccountID)
        .task(id: AssetReadIdentity(publication: state.presentationPublicationFence(), locator: preview?.assets.first.flatMap {
            state.assetKey($0.id, ownerAccountID: chat.ownerAccountID, messageSource: assetSource)
        }, invalidation: state.assetReadRevision)) {
            if let reference = preview?.assets.first {
                await state.loadAsset(id: reference.id, ownerAccountID: chat.ownerAccountID, messageSource: assetSource)
            }
        }
    }
}

private struct ChatObservationTaskID: Hashable {
    let chatID: ChatLocator
    let messageID: String?
    let active: Bool
    let sessionAuthorizationContextID: UUID
}

private struct ChatComposerIdentity: Hashable {
    let chatID: ChatLocator
    let sessionAuthorizationContextID: UUID
}

struct MessageScrollSnapshot: Equatable {
    let destination: ChatDestination
    let authorizationContextID: UUID
    let messageIDs: [String]
    var ownSend: AppState.MessageSendTarget? = nil
}

enum MessageScrollTarget: Equatable {
    case latest(String)
    case focused(String)
    case earlier(String)

    var messageID: String {
        switch self {
        case .latest(let id), .focused(let id), .earlier(let id): id
        }
    }

    var anchor: UnitPoint {
        switch self {
        case .latest: .bottom
        case .focused: .center
        case .earlier: .top
        }
    }
}

struct MessageScrollState {
    private var previous: MessageScrollSnapshot?
    private var positioned = false
    var followsLatest = true
    // Declare the edge before the ScrollView's first layout. An automatic
    // position can adopt the oldest visible row before onChange issues its
    // initial command, especially while the keyboard host is being sized.
    var position = ScrollPosition(idType: String.self, edge: .bottom)

    mutating func scroll(to target: MessageScrollTarget) {
        switch target {
        case .latest:
            // An edge command remains at the end as row/viewport sizes change,
            // even if SwiftUI already reported the latest visible Message ID.
            position.scrollTo(edge: .bottom)
        case .focused, .earlier:
            position.scrollTo(id: target.messageID, anchor: target.anchor)
        }
    }

    mutating func target(for snapshot: MessageScrollSnapshot,
                         viewportMessageID: String? = nil) -> MessageScrollTarget? {
        let sameOpening = previous?.destination == snapshot.destination &&
            previous?.authorizationContextID == snapshot.authorizationContextID
        if !sameOpening {
            positioned = false
            followsLatest = snapshot.destination.messageID == nil
        }
        defer { previous = snapshot }
        guard let latest = snapshot.messageIDs.last else { positioned = false; return nil }
        if sameOpening, let sent = snapshot.ownSend,
           sent.source.chatID == snapshot.destination.chatID,
           previous?.ownSend?.submissionID != sent.submissionID,
           snapshot.messageIDs.contains(sent.source.messageID) {
            // Deliberate local Send reveals the final-shaped pending row now,
            // independently of network admission or the author's other devices.
            positioned = true
            followsLatest = true
            return .latest(sent.source.messageID)
        }
        if !positioned {
            if let focused = snapshot.destination.messageID {
                guard snapshot.messageIDs.contains(focused) else { return nil }
                positioned = true
                return .focused(focused)
            }
            positioned = true
            followsLatest = true
            return .latest(latest)
        }
        if !followsLatest, let previousFirst = previous?.messageIDs.first, previous?.messageIDs.last == latest,
           snapshot.messageIDs.first != previousFirst, snapshot.messageIDs.contains(previousFirst) {
            if let viewportMessageID, previous?.messageIDs.contains(viewportMessageID) == true,
               snapshot.messageIDs.contains(viewportMessageID) { return .earlier(viewportMessageID) }
            return .earlier(previousFirst)
        }
        guard let previousLatest = previous?.messageIDs.last, previousLatest != latest,
              followsLatest else { return nil }
        // A committed own Message replaces its optimistic identity. Keep the
        // newest row selected after that replacement, including an empty Chat.
        guard snapshot.messageIDs.contains(previousLatest) ||
                (snapshot.ownSend?.source.messageID == latest &&
                 snapshot.ownSend?.submissionID == previous?.ownSend?.submissionID) else { return nil }
        followsLatest = true
        return .latest(latest)
    }
}

// A current readable Chat supplies only the
// deliberate participant choice; Engine admits the independent Call.
extension AppState {
    func chatCallOpening(_ destination: ChatLocator, media: CallMedia) -> CallOpening? {
        guard !isChatUnavailable(destination), let chat = chats.first(where: { $0.id == destination }),
              ChatCallHeaderState(chat: chat, destination: destination, currentMember: currentMemberIdentity,
                  connections: memberConnections(in: chat), blockedMembers: memberSafety?.blockedMembers ?? []) == .available,
              !chat.participants.contains(where: { memberSafety?.blockedMembers.contains($0.member) == true }) else { return nil }
        return callOpening(.start(invitation: CallInvitation(participants: chat.participants.map(\.member)), media: media))
    }
}

enum ChatCallHeaderState: Equatable {
    case hidden
    case requiresConnection
    case available

    init(chat: Chat?, destination: ChatLocator, currentMember: MemberIdentity?,
         connections: [MemberConnection], blockedMembers: [MemberIdentity] = []) {
        guard let chat, chat.form.isLive, chat.id == destination, let currentMember,
              (2...4).contains(chat.participants.count),
              Set(chat.participants.map(\.member)).count == chat.participants.count,
              chat.participants.contains(where: { $0.member == currentMember }),
              !chat.participants.contains(where: { blockedMembers.contains($0.member) }) else {
            self = .hidden
            return
        }
        if chat.canStartCall(currentMember: currentMember, connections: connections) {
            self = .available
        } else if chat.profileMember(currentMember: currentMember) != nil {
            self = .requiresConnection
        } else {
            self = .hidden
        }
    }
}


// A lazy history row emits an action; the stable Chat owns its exact read scope.
private struct ChatMessageRoute {
    enum Action { case forward, reactions }
    let id = UUID()
    let action: Action
    let chatID: ChatLocator
    let messageID: String
    let scope: PersonalPresentation.Scope
}


// Inspection belongs to this exact Chat opening, not the composer's send attempt.
private struct ChatScheduledMessagesRoute {
    let id = UUID()
    let context: ChatEditingBuffers.Context
    let fence: AppState.PresentationPublicationFence
    let tab: AppTab
}

// The exact Chat opening owns the one-shot
// acquisition and captured send intent, without another draft or input panel.
@MainActor @Observable final class ChatLocationOpening {
    let id = UUID()
    let context: ChatEditingBuffers.Context
    let fence: AppState.PresentationPublicationFence
    let tab: AppTab
    let location: CurrentMessageLocation
    @ObservationIgnored private weak var attachmentOwner: ChatAttachmentEditing?
    private(set) var closed = false

    init(context: ChatEditingBuffers.Context, fence: AppState.PresentationPublicationFence, tab: AppTab,
         attachmentOwner: ChatAttachmentEditing, state: AppState, location: CurrentMessageLocation = CurrentMessageLocation()) {
        self.context = context; self.fence = fence; self.tab = tab
        self.attachmentOwner = attachmentOwner; self.location = location
        location.available = { [weak self, weak state] in
            guard let self, let state else { return false }
            return isCurrent(in: state)
        }
    }

    func isCurrent(in state: AppState) -> Bool {
        !closed && UIApplication.shared.applicationState != .background &&
            context == chatEditingContext(state: state, chatID: context.chatID) &&
            state.selectedTab == tab && attachmentOwner?.isBound(to: context) == true &&
            state.canStageAttachment(in: .chat(context.chatID), admittedUnder: fence) &&
            state.chats.contains(where: { $0.id == context.chatID && $0.form.isLive &&
                $0.participants.contains(where: { $0.member == context.member }) })
    }

    func close() { closed = true; location.cancel() }
}

struct ChatDetailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let destination: ChatDestination
    let showsNavigationTitle: Bool
    let normalTabBarVisibility: Visibility
    @State private var showsSharedFiles = false
    @State private var reportOpening: SafetyReportOpening?
    @State private var showsTextMessages = false
    @State private var showsConnection = false
    @State private var showsMemberDetails = false
    @State private var peopleScope: PersonalPresentation.Scope?
    @State private var messageRoute: ChatMessageRoute?
    @State private var scheduledMessagesRoute: ChatScheduledMessagesRoute?
    @State private var locationOpening: ChatLocationOpening?
    @Namespace private var audioNamespace
    @State private var alerts = ChatAlertsPresentation()
    @State private var alertsTab: AppTab?
    @State private var attachmentEditing = ChatAttachmentEditing()
    @State private var photoEditing: MediaLibraryEditing

    private struct AlertsTaskID: Equatable {
        let scope: PersonalPresentation.Scope
        let chatID: ChatLocator
        let active: Bool
    }

    @ViewBuilder private var alertsMenu: some View {
        if let muted = alerts.muted(in: state, chatID: destination.chatID) {
            Toggle(isOn: Binding(get: { muted }, set: { alerts.setMuted($0, state: state, chatID: destination.chatID) })) {
                SwiftUI.Label(localized("Hide Alerts"), systemImage: "bell.slash")
            }
            .disabled(alerts.busy).accessibilityValue(localized(muted ? "On" : "Off"))
            .accessibilityIdentifier("chat-hide-alerts")
            if alerts.busy { Text(localized("Updating alerts…")) }
        } else {
            Button(localized(alerts.busy ? "Hide Alerts — Loading…" : "Hide Alerts — Unavailable")) {}
                .disabled(true).accessibilityIdentifier("chat-hide-alerts-unavailable")
        }
        if alerts.failed {
            Button(localized(alerts.muted(in: state, chatID: destination.chatID) == nil ?
                "Couldn’t load alerts. Try again" : "Couldn’t change alerts. Reload")) {
                Task { await alerts.load(state: state, chatID: destination.chatID) }
            }
            .disabled(alerts.busy).accessibilityIdentifier("chat-hide-alerts-retry")
        }
    }

    init(destination: ChatDestination, showsNavigationTitle: Bool = true,
         normalTabBarVisibility: Visibility = .hidden) {
        self.destination = destination
        self.showsNavigationTitle = showsNavigationTitle
        self.normalTabBarVisibility = normalTabBarVisibility
        _photoEditing = State(initialValue: MediaLibraryEditing())
    }


    private var chat: Chat? { state.chats.first { $0.id == destination.chatID } }
    private var callHeaderState: ChatCallHeaderState {
        ChatCallHeaderState(chat: chat, destination: destination.chatID,
            currentMember: state.currentMemberIdentity, connections: state.memberConnections(in: chat),
            blockedMembers: state.memberSafety?.blockedMembers ?? [])
    }
    private var messages: [Message] { state.messages[destination.chatID] ?? [] }
    private var isUnavailable: Bool { state.isChatUnavailable(destination.chatID) }
    private var isAccessible: Bool {
        canPresentMessageComposer(
            authenticated: state.isAuthenticated,
            chatExists: chat != nil,
            unavailable: isUnavailable
        )
    }
    private var hasLiveComposer: Bool { isAccessible && chat?.form.isLive == true }
    private var canSendOrdinaryMessage: Bool {
        hasLiveComposer && state.canComposeOrdinaryMessage(in: destination.chatID)
    }
    private var canReport: Bool {
        guard hasLiveComposer, let member = state.currentMemberIdentity else { return false }
        return chat?.participants.contains { $0.member == member } == true
    }

    private func openReport(messageID: String? = nil) {
        guard canReport, let chat else { return }
        let subject: SafetyReportSubject
        if chat.participants.contains(where: { $0.member.accountID != chat.ownerAccountID }) {
            if let messageID { subject = .personalMessage(chat.locator, messageID: messageID) }
            else { subject = .personalChat(chat.locator) }
        } else if let messageID {
            subject = .message(chatID: chat.chatID, messageID: messageID)
        } else {
            subject = .chat(chat.chatID)
        }
        reportOpening = SafetyReportOpening(subject: subject, fence: state.presentationPublicationFence())
    }

    private var navigationPhotoSize: CGFloat {
        if #available(iOS 26.0, *) { 60 } else { 48 }
    }

    private func navigationPhoto(_ chat: Chat) -> some View {
        Button(action: openMemberDetails) {
            MemberAvatar(name: state.chatTitle(chat),
                memberID: state.localMemberID(chat.profileMember(currentMember: state.currentMemberIdentity)), size: navigationPhotoSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.chatTitle(chat))
        .accessibilityIdentifier("chat-member-photo")
    }

    private func navigationIdentity(_ chat: Chat) -> some View {
        Button(action: openMemberDetails) {
            HStack(spacing: 4) {
                Text(state.chatTitle(chat)).lineLimit(2).multilineTextAlignment(.center)
                    .accessibilityIdentifier("chat-navigation-title")
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.primary)
        .accessibilityIdentifier("chat-member-details")
    }

    private var showsIdentityHeader: Bool { chat?.form.isLive == true && isAccessible }

    @ViewBuilder private func navigationName(_ chat: Chat) -> some View {
        if #available(iOS 26.0, *) {
            navigationIdentity(chat).font(.body.weight(.semibold))
                .buttonStyle(.glass).buttonBorderShape(.capsule)
        } else { navigationIdentity(chat).font(.caption).buttonStyle(.plain) }
    }

    private func identityHeader(_ chat: Chat) -> some View {

        // Public inline titles cannot reserve the complete photo/name stack.
        // Keep it as content below the real system navigation bar;
        // NavigationStack owns Back, its gesture and the Details toolbar.
        VStack(spacing: 0) {
            navigationPhoto(chat)
            navigationName(chat)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-identity-header")
    }

    private var navigationDetails: some View {
        Menu {
            if callHeaderState != .hidden {
                Button(localized("Video Call"), systemImage: "video") {
                    guard callHeaderState == .available,
                          let opening = state.chatCallOpening(destination.chatID, media: .video) else { return }
                    Task { await state.presentCall(opening) }
                }
                .disabled(callHeaderState != .available)
                .accessibilityHint(localized(callHeaderState == .requiresConnection ? "Connect to make audio and video calls." : "Start a video call."))
                .accessibilityIdentifier("chat-call")
                Button(localized("Audio Call"), systemImage: "phone") {
                    guard callHeaderState == .available,
                          let opening = state.chatCallOpening(destination.chatID, media: .audio) else { return }
                    Task { await state.presentCall(opening) }
                }
                .disabled(callHeaderState != .available)
                .accessibilityHint(localized(callHeaderState == .requiresConnection ? "Connect to make audio and video calls." : "Start an audio call."))
                .accessibilityIdentifier("chat-audio-call")
            }
            NavigationLink {
                ChatSearchView(chatID: destination.chatID)
            } label: {
                SwiftUI.Label(localized("Search this chat"), systemImage: "magnifyingglass")
            }
            .accessibilityIdentifier("chat-search")
            if chat?.form.isLive == true {
                Button(localized(chat?.profileMember(currentMember: state.currentMemberIdentity) != nil
                    ? "Profile" : "People"), systemImage: "person.crop.circle") {
                    openMemberDetails()
                }
                .accessibilityIdentifier("chat-member-details-menu")
                if destination.chatID.ownerAccountID == state.connection?.accountID {
                    Button(localized("Text messages"), systemImage: "phone.bubble") {
                        showsTextMessages = true
                    }
                }
            }
            Button(localized("Shared Files"), systemImage: "paperclip") {
                showsSharedFiles = true
            }
            .accessibilityIdentifier("chat-shared-files")
            if chat?.form.isLive == true { Section { alertsMenu } }
            if callHeaderState != .hidden,
               chat?.profileMember(currentMember: state.currentMemberIdentity) != nil {
                Button(localized("Connection"), systemImage: "person.crop.circle.badge.checkmark") {
                    showsConnection = true
                }
            }
            if canReport {
                Button(localized("Report Chat"), systemImage: "exclamationmark.bubble") { openReport() }
                    .accessibilityIdentifier("report-chat")
            }
        } label: {
            MoreActionsLabel(title: localized("Details"))
        }
        .accessibilityIdentifier("chat-details-menu")
    }

    private func observedChatContent(state: AppState) -> some View {
        ChatKeyboardViewport {
            VStack(spacing: 0) {
                ChatMessageHistory(destination: destination, chat: chat, isAccessible: isAccessible,
                    audioNamespace: audioNamespace, audioTransition: attachmentEditing.sentAudioGeometry,
                    openForward: { openMessageRoute(.forward, messageID: $0) },
                    openReactions: { openMessageRoute(.reactions, messageID: $0) },
                    openReport: canReport ? { openReport(messageID: $0) } : nil)
                    .accessibilityIdentifier("chat-detail-" + destination.chatID.chatID)
                    .frame(minHeight: 0, maxHeight: .infinity)
                if canSendOrdinaryMessage {
                    MessageComposer(chatID: destination.chatID, audioNamespace: audioNamespace,
                        attachmentEditing: attachmentEditing, photoEditing: photoEditing,
                        openScheduledMessages: openScheduledMessages, locationOpening: locationOpening,
                        openLocation: openLocation)
                        .id(ChatComposerIdentity(
                            chatID: destination.chatID,
                            sessionAuthorizationContextID: state.sessionAuthorizationContextID
                        ))
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("chat-message-composer")
                } else if isAccessible, chat?.form.imported != nil {
                    Text(localized("Imported history · Read-only")).font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(.bar).accessibilityIdentifier("chat-imported-read-only")
                } else if hasLiveComposer {
                    Text(localized("Earlier messages · Read-only")).font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(.bar).accessibilityIdentifier("chat-private-read-only")
                }
            }
            .animation(reduceMotion || attachmentEditing.sentAudioGeometry == nil ? nil : .smooth(duration: 0.4),
                value: attachmentEditing.sentAudioGeometry?.id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // This container owns keyboard avoidance using UIKit's current frame;
        // SwiftUI continues to own navigation and tab-bar safe areas.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .environment(\.assetOwnerAccountID, destination.chatID.ownerAccountID)
        .navigationTitle(showsNavigationTitle ?
            (chat.map(state.chatTitle) ?? "") : "")
        // Preserve the navigation item's semantic title, but show the live
        // identity only once, as the full tappable content block below it.
        .toolbar(removing: showsIdentityHeader ? .title : nil)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.navigationStack)
        .toolbar {
            if isAccessible {
                ToolbarItem(placement: .topBarTrailing) { navigationDetails }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let chat, isAccessible, callHeaderState == .requiresConnection {
                DirectConnectionControls(chat: chat)
                    .padding(.horizontal).padding(.bottom, 8)
                    .background(Color(uiColor: .systemBackground))
            }
        }
        .onAppear { alertsTab = state.selectedTab }
        .task(id: AlertsTaskID(scope: state.personalPresentationScope, chatID: destination.chatID,
            active: alertsTab == state.selectedTab && scenePhase == .active && isAccessible && chat?.form.isLive == true)) {
            guard chat?.form.isLive == true, alertsTab == state.selectedTab, scenePhase == .active, isAccessible else { alerts.clear(); return }
            await alerts.load(state: state, chatID: destination.chatID)
        }
        .onChange(of: state.selectedTab) { alerts.clear() }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            state.endChatObservation(destination.chatID)
        }
    }

    var body: some View {
        let admittedContext = chatEditingContext(state: state, chatID: destination.chatID)
        let fence = state.presentationPublicationFence()
        let owner = attachmentEditing
        let state = state, chatID = destination.chatID
        chatNavigationContent(state: state)
        .onChange(of: state.sessionAuthorizationContextID) {
            photoEditing.cancel()
            attachmentEditing.bind(nil)
            showsSharedFiles = false
            showsTextMessages = false
            showsConnection = false
            showsMemberDetails = false
            peopleScope = nil
            state.endChatWindow(destination.chatID)
            state.endChatObservation(destination.chatID)
        }
        .onChange(of: state.personalPresentationScope) { attachmentEditing.bind(nil) }
        .onChange(of: AudioAttachmentAdmission(state: state, scope: .chat(chatID))) { _, _ in
            attachmentEditing.validateAudio(in: state)
        }
        .onChange(of: isAccessible) { _, accessible in
            if !accessible { attachmentEditing.bind(nil) }
        }
        .onChange(of: hasLiveComposer) { _, available in
            if !available { photoEditing.cancel() }
        }
        .onDisappear {
            alerts.clear(); alertsTab = nil
            state.endChatWindow(destination.chatID)
            state.endChatObservation(destination.chatID)
        }
        .modifier(AttachmentMediaEditor(editor: photoEditing, scope: .chat(chatID)) { [weak owner] replacement, original in
            if let original {
                guard case .attachment(let expected) = original,
                      owner?.attachment(for: admittedContext) == expected else {
                    Task { await state.discardStagedAttachment(replacement, scope: .chat(chatID), quarantineConnection: fence.connection) }
                    return
                }
            }
            replaceChatEditingAttachment(replacement, state: state, chatID: chatID,
                context: admittedContext, fence: fence, owner: owner)
        })
        // A compact Chat push hides
        // destination tabs. In a split view the app still needs its tab switcher.
        .modifier(MediaEditingWorkspace(normalTabBarVisibility: normalTabBarVisibility))
    }

    // Resolve Chat destinations separately from authorization/cleanup and the
    // outer media workspace. This is the same view chain, without a new owner.
    private func chatNavigationContent(state: AppState) -> some View {
        observedChatContent(state: state)
        .safeAreaInset(edge: .top, spacing: 0) { messageReactionInset }
        .safeAreaInset(edge: .top, spacing: 0) {
            if showsIdentityHeader, let chat { identityHeader(chat) }
        }
        .navigationDestination(isPresented: forwardRoutePresentation) { messageForwardDestination }
        .navigationDestination(isPresented: scheduledMessagesPresentation) { scheduledMessagesDestination }
        .onChange(of: locationOpening.map { $0.isCurrent(in: state) } ?? false) { _, current in
            if !current { closeCurrentLocation() }
        }
        .onDisappear { closeCurrentLocation() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { closeCurrentLocation() }
        }
        .alert(localized("Couldn’t send location"), isPresented: Binding(
            get: { locationOpening?.location.failure != nil },
            set: { if !$0 { closeCurrentLocation() } }
        ), presenting: locationOpening?.location.failure) { failure in
            if failure == .denied {
                Button(localized("Open Settings")) { closeCurrentLocation(); openBasstokSettings() }
            }
            Button(localized("OK"), role: .cancel) { closeCurrentLocation() }
        } message: { failure in
            Text(failure.message)
        }
        .sheet(item: $reportOpening) { SafetyReportForm(opening: $0) }
        .onChange(of: state.selectedTab) { messageRoute = nil; reportOpening = nil }
        .onChange(of: canReport) { _, allowed in if !allowed { reportOpening = nil } }
        .navigationDestination(isPresented: $showsSharedFiles) {
            if isAccessible {
                ChatFilesView(chatID: destination.chatID)
                    .environment(\.assetOwnerAccountID, destination.chatID.ownerAccountID)
            }
        }
        .navigationDestination(isPresented: $showsMemberDetails) {
            if let chat, isAccessible,
               let memberID = chat.profileMember(currentMember: state.currentMemberIdentity),
               memberID.accountID == state.connection?.accountID {
                MemberProfileView(memberID: memberID.memberID, embedded: true)
                    .id(ChatComposerIdentity(chatID: chat.id,
                        sessionAuthorizationContextID: state.sessionAuthorizationContextID))
            }
        }
        .navigationDestination(isPresented: Binding(get: { peopleScope != nil }, set: { if !$0 { peopleScope = nil } })) {
            if let chat, isAccessible, peopleScope == state.personalPresentationScope {
                List(chat.participantMembers.filter { presentation in
                    chat.participants.contains { $0.member == presentation.member }
                }) { participant in
                    let name = participant.identityLabel ?? localized("Member")
                    let memberID = state.localMemberID(participant.member)
                    NavigationLink {
                        if let memberID { MemberProfileView(memberID: memberID, embedded: true) }
                    } label: {
                        HStack(spacing: 12) {
                            MemberAvatar(name: name, memberID: memberID, size: 36)
                            Text(name)
                        }.frame(minHeight: 44)
                    }
                    .disabled(memberID == nil)
                    .accessibilityLabel(localized("View {0}’s profile", name))
                    .accessibilityIdentifier("profile-\(memberID ?? "")")
                }
                .navigationTitle(localized("People"))
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onChange(of: state.personalPresentationScope) {
            peopleScope = nil; showsSharedFiles = false; showsConnection = false
            showsMemberDetails = false; showsTextMessages = false
        }
        .navigationDestination(isPresented: $showsTextMessages) {
            if isAccessible {
                ChatPhoneView(chatID: destination.chatID)
                    .id(ChatComposerIdentity(chatID: destination.chatID,
                        sessionAuthorizationContextID: state.sessionAuthorizationContextID))
            }
        }
        .onChange(of: isAccessible) { _, accessible in
            if !accessible {
                alerts.clear(); showsTextMessages = false
                showsMemberDetails = false; peopleScope = nil
                showsSharedFiles = false; showsConnection = false
            }
        }
        .onChange(of: destination.chatID) {
            reportOpening = nil
            showsTextMessages = false; showsMemberDetails = false
            peopleScope = nil; showsSharedFiles = false; showsConnection = false
        }
        .navigationDestination(isPresented: $showsConnection) {
            List {
                if let chat, isAccessible { DirectConnectionControls(chat: chat, showsAccepted: true) }
            }
            .navigationTitle(localized("Connection"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var forwardRoutePresentation: Binding<Bool> {
        Binding(
            get: {
                guard let route = messageRoute, case .forward = route.action else { return false }
                return messageRouteIsCurrent(route)
            },
            set: { [opening = messageRoute] presented in
                // A navigation dismissal belongs only to the captured Forward,
                // never to a replacement inline reactions opening.
                guard !presented, let opening, case .forward = opening.action else { return }
                closeMessageRoute(opening)
            }
        )
    }

    private var scheduledMessagesPresentation: Binding<Bool> {
        Binding(
            get: {
                guard let route = scheduledMessagesRoute else { return false }
                return scheduledMessagesRouteIsCurrent(route)
            },
            set: { [opening = scheduledMessagesRoute] presented in
                guard !presented, let opening else { return }
                closeScheduledMessages(opening)
            }
        )
    }

    @ViewBuilder private var scheduledMessagesDestination: some View {
        if let route = scheduledMessagesRoute {
            ScheduledSendsView(chatID: route.context.chatID,
                available: { scheduledMessagesRouteIsCurrent(route) })
                .id(route.id)
                .onChange(of: scheduledMessagesRouteIsCurrent(route), initial: true) { _, current in
                    if !current { closeScheduledMessages(route) }
                }
        }
    }

    private func scheduledMessagesRouteIsCurrent(_ route: ChatScheduledMessagesRoute) -> Bool {
        scheduledMessagesRoute?.id == route.id && route.context.chatID == destination.chatID &&
            route.context == chatEditingContext(state: state, chatID: destination.chatID) &&
            state.canPublishPresentation(route.fence) && route.tab == state.selectedTab && hasLiveComposer &&
            chat?.participants.contains(where: { $0.member == route.context.member }) == true
    }

    private func openScheduledMessages() {
        guard hasLiveComposer, let context = chatEditingContext(state: state, chatID: destination.chatID) else { return }
        let route = ChatScheduledMessagesRoute(context: context, fence: state.presentationPublicationFence(), tab: state.selectedTab)
        scheduledMessagesRoute = route
        if !scheduledMessagesRouteIsCurrent(route) { scheduledMessagesRoute = nil }
    }

    private func closeScheduledMessages(_ route: ChatScheduledMessagesRoute) {
        guard scheduledMessagesRoute?.id == route.id else { return }
        scheduledMessagesRoute = nil
    }

    private func openLocation() -> Bool {
        guard hasLiveComposer, locationOpening == nil,
              let context = chatEditingContext(state: state, chatID: destination.chatID),
              attachmentEditing.isBound(to: context) else { return false }
        let opening = ChatLocationOpening(context: context, fence: state.presentationPublicationFence(),
            tab: state.selectedTab, attachmentOwner: attachmentEditing, state: state)
        guard opening.isCurrent(in: state) else { opening.close(); return false }
        locationOpening = opening
        opening.location.request { [weak opening] point in
            guard let opening else { return }
            sendLocation(opening, point)
        }
        return true
    }

    private func closeLocation(_ opening: ChatLocationOpening) {
        guard locationOpening === opening else { return }
        closeCurrentLocation()
    }

    private func closeCurrentLocation() {
        locationOpening?.close(); locationOpening = nil
    }

    private func sendLocation(_ opening: ChatLocationOpening, _ point: MessageLocation) {
        guard locationOpening === opening, opening.isCurrent(in: state), point.isValid,
              opening.location.point == point else { return }
        let state = state
        let context = opening.context
        // The menu captured this send intent. The existing outbox owns the
        // accepted point; the editor's unrelated text, files and reply stay put.
        Task { @MainActor [weak opening] in
            guard let opening, locationOpening === opening, opening.isCurrent(in: state),
                  !Task.isCancelled else { return }
            closeLocation(opening)
            await state.sendMessage(body: "", attachments: [], chatID: context.chatID, location: point)
        }
    }

    @ViewBuilder private var messageForwardDestination: some View {
        if let route = messageRoute, case .forward = route.action {
            Group {
                if messageRouteIsCurrent(route) {
                    MessageForwardView(source: MessageForwardSource(ownerAccountID: route.chatID.ownerAccountID,
                        chatID: route.chatID.chatID, messageID: route.messageID), scope: route.scope,
                        available: { messageRouteIsCurrent(route) }, close: { closeMessageRoute(route) })
                }
            }
            .id(route.id)
            .environment(\.assetOwnerAccountID, route.chatID.ownerAccountID)
            .onChange(of: messageRouteIsCurrent(route), initial: true) { _, current in
                if !current { closeMessageRoute(route) }
            }
        }
    }

    @ViewBuilder private var messageReactionInset: some View {
        if let route = messageRoute, case .reactions = route.action {
            // Keep this owner mounted to observe invalidation even when its
            // private contents disappear. History and composer remain in place.
            Group {
                if messageRouteIsCurrent(route) {
                    MessageReactionsView(chatID: route.chatID, messageID: route.messageID,
                        available: { messageRouteIsCurrent(route) }, close: { closeMessageRoute(route) })
                }
            }
            .id(route.id)
            .environment(\.assetOwnerAccountID, route.chatID.ownerAccountID)
            .onChange(of: messageRouteIsCurrent(route), initial: true) { _, current in
                if !current { closeMessageRoute(route) }
            }
        }
    }


    private func messageRouteIsCurrent(_ route: ChatMessageRoute) -> Bool {
        guard messageRoute?.id == route.id, route.chatID == destination.chatID,
              route.scope == state.personalPresentationScope, hasLiveComposer,
              let member = state.currentMemberIdentity,
              chat?.participants.contains(where: { $0.member == member }) == true else { return false }
        // Absence from a bounded history window is not withdrawal. Exact reads
        // still authorize the target; an observed tombstone does close it.
        return messages.first(where: { $0.id == route.messageID })?.deletedAt == nil
    }

    private func openMessageRoute(_ action: ChatMessageRoute.Action, messageID: String) {
        let route = ChatMessageRoute(action: action, chatID: destination.chatID,
            messageID: messageID, scope: state.personalPresentationScope)
        guard !messageID.isEmpty, hasLiveComposer else { return }
        messageRoute = route
        if !messageRouteIsCurrent(route) { messageRoute = nil }
    }

    private func closeMessageRoute(_ route: ChatMessageRoute) {
        guard messageRoute?.id == route.id else { return }
        messageRoute = nil
    }


    private func openMemberDetails() {
        guard let chat, isAccessible, chat.form.isLive else { return }
        if let member = chat.profileMember(currentMember: state.currentMemberIdentity),
           member.accountID == state.connection?.accountID {
            showsMemberDetails = true
        } else {
            peopleScope = state.personalPresentationScope
        }
    }

}

// Scroll position, read visibility and selected playback belong inside the
// existing keyboard host. They must not replace its root/composer on every pan.
private struct ChatMessageHistory: View {
    @Environment(AppState.self) private var state
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let destination: ChatDestination
    let chat: Chat?
    let isAccessible: Bool
    let audioNamespace: Namespace.ID
    let audioTransition: (attachmentID: String, id: UUID)?
    let openForward: (String) -> Void
    let openReactions: (String) -> Void
    let openReport: ((String) -> Void)?
    @State private var visibleRowIDs: Set<String> = []
    @State private var markedReadMessageID: String?
    @State private var receipts = ChatReadReceipts(items: [])
    @State private var messageScroll = MessageScrollState()
    @State private var viewportMessageID: String?
    @State private var selectedAudioAttachment: String?
    @State private var windowAction: Task<Void, Never>?
    @State private var replyJumpFailed = false
    @State private var replyJumpTarget: String?
    @State private var observedDestination: ChatDestination?

    private struct ReplyJumpTaskID: Equatable {
        let scope: PersonalPresentation.Scope
        let chatID: ChatLocator
        let target: String?
    }

    private struct VisibleReadTaskID<Target: Equatable>: Equatable {
        let chatID: ChatLocator
        let authorizationContextID: UUID
        let target: Target
    }

    private var messages: [Message] { state.messages[destination.chatID] ?? [] }

    private var connectedPeer: MemberIdentity? {
        guard let other = chat?.directOtherMember(currentMember: state.currentMemberIdentity),
              state.memberConnectionStatus(with: other).connection?.status == .accepted
        else { return nil }
        return other
    }

    private func senderName(for memberID: MemberIdentity) -> String? {
        chat?.participantMembers.first(where: { $0.id == memberID })?.displayName
    }

    private func positionHistory(_ target: MessageScrollTarget, animated: Bool = true) {
        let rowID = state.messageRowID(chatID: destination.chatID, messageID: target.messageID)
        let presentedTarget: MessageScrollTarget
        switch target {
        case .latest: presentedTarget = .latest(rowID)
        case .focused: presentedTarget = .focused(rowID)
        case .earlier: presentedTarget = .earlier(rowID)
        }
        let recordedAudio = audioTransition.map { transition in
            messages.first(where: { $0.id == target.messageID })?.assets.contains {
                state.messageAttachmentRowID(chatID: destination.chatID, messageID: target.messageID, assetID: $0.id) == transition.attachmentID
            } == true
        } ?? false
        withAnimation(!animated || reduceMotion ? nil : (recordedAudio ? .smooth(duration: 0.4) : .easeOut(duration: 0.2))) {
            messageScroll.scroll(to: presentedTarget)
        }
    }

    var body: some View {
        let visibleMessages = messages
        let rows = visibleMessages.enumerated().map { index, message in
            (index: index, message: message,
             rowID: state.messageRowID(chatID: destination.chatID, messageID: message.id))
        }
        let visibleMessageIDs = isAccessible && !visibleRowIDs.isEmpty
            ? Set(rows.lazy.filter { visibleRowIDs.contains($0.rowID) }.map { $0.message.id })
            : []
        let readThrough = connectedPeer.flatMap { receipts.readThroughIndex(member: $0, in: visibleMessages) }
        let lastOwnMessageID = visibleMessages.last { $0.author == state.currentMemberIdentity }?.id
        let history = ScrollView {
            LazyVStack(spacing: 7) {
                if !isAccessible {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("Chat unavailable"), systemImage: "lock")
                    } description: {
                        Text(localized("This chat was removed or your access changed."))
                            .foregroundStyle(Color.primary.opacity(0.72))
                    }
                    .frame(minHeight: 400)
                    .accessibilityIdentifier("chat-unavailable")
                } else if !messages.isEmpty {
                    if state.messageWindows[destination.chatID]?.hasEarlier == true {
                        Button(localized("Load Earlier Messages")) {
                            windowAction?.cancel()
                            messageScroll.followsLatest = false
                            windowAction = Task { await state.loadEarlierMessages(chatID: destination.chatID) }
                        }
                        .disabled(state.isLoadingChatMessages(destination.chatID))
                        .padding()
                        .accessibilityIdentifier("load-earlier-messages")
                    }
                    ForEach(rows, id: \.rowID) { entry in
                        let index = entry.index
                        let message = entry.message
                        VStack(spacing: 7) {
                            if let date = message.createdAt?.basstokDate,
                               index == 0 || (visibleMessages[index - 1].createdAt?.basstokDate.map({ previousDate in
                                       !calendar.isDate(previousDate, inSameDayAs: date)
                                   }) ?? true) {
                                HStack(spacing: 4) {
                                    Text(date.basstokRelativeText(calendar: calendar, locale: locale))
                                        .fontWeight(.semibold)
                                        .accessibilityIdentifier("message-day-" + message.id)
                                    if chat?.form.isLive == true {
                                        Text(date, style: .time)
                                            .accessibilityIdentifier("message-day-time-" + message.id)
                                    }
                                }
                                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 10)
                            }
                            MessageBubble(
                                message: message,
                                chatID: destination.chatID,
                                isCurrentMember: message.author != nil && message.author == state.currentMemberIdentity,
                                senderName: chat?.participantMembers.count == 2 ? nil : message.author.flatMap { senderName(for: $0) },
                                pending: state.pendingMutationIDs.contains(message.id),
                                failed: state.failedMutationIDs.contains(message.id),
                                audioNamespace: audioNamespace, audioTransition: audioTransition,
                                selectedAudioAttachment: $selectedAudioAttachment,
                                read: chat?.form.isLive == true && message.id == lastOwnMessageID && readThrough.map { index <= $0 } == true,
                                readOnly: chat?.form.isLive != true,
                                openForward: { openForward(message.id) },
                                openReactions: { openReactions(message.id) },
                                openReport: openReport,
                                jumpToReply: { target in
                                    windowAction?.cancel()
                                    replyJumpTarget = target
                                }
                            )
                        }
                        .id(entry.rowID)
                    }
                    if state.messageWindows[destination.chatID]?.hasLater == true {
                        Button(localized("Newer messages")) {
                            windowAction?.cancel()
                            windowAction = Task { await state.loadNewerMessages(chatID: destination.chatID) }
                        }
                        .disabled(state.isLoadingChatMessages(destination.chatID))
                        .padding()
                        .accessibilityIdentifier("load-newer-messages")
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task(id: ReplyJumpTaskID(scope: state.personalPresentationScope,
            chatID: destination.chatID, target: replyJumpTarget)) {
            guard let target = replyJumpTarget else { return }
            let chatID = destination.chatID
            let fence = state.presentationPublicationFence()
            let scope = state.personalPresentationScope
            defer { if replyJumpTarget == target { replyJumpTarget = nil } }
            let opened = await state.openChatMessage(chatID: chatID, messageID: target)
            guard !Task.isCancelled, state.canPublishPresentation(fence), scope == state.personalPresentationScope else { return }
            if opened {
                messageScroll.followsLatest = false
                positionHistory(.focused(target))
            } else { replyJumpFailed = true }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemBackground))
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // Own Send follows the new row through attachment and keyboard sizing.
        // A deliberate drag opts out, preserving ordinary background updates.
        .defaultScrollAnchor(messageScroll.followsLatest ? .bottom : nil, for: .sizeChanges)
        .scrollPosition($messageScroll.position, anchor: messageScroll.followsLatest ? .bottom : .top)
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.5) { ids in
            let visible = Set(ids)
            if visibleRowIDs != visible { visibleRowIDs = visible }
        }
        .onChange(of: messageScroll.position.viewID(type: String.self)) { _, current in
            // This ID is a read/pagination hint; ScrollPosition owns commands.
            viewportMessageID = rows.first { $0.rowID == current }?.message.id
        }
        .onChange(of: viewportMessageID) {
            state.setChatViewport(chatID: destination.chatID,
                messageID: viewportMessageID, followsLatest: messageScroll.followsLatest)
        }
        .onScrollPhaseChange { previous, current, context in
            if current == .interacting { messageScroll.followsLatest = false }
            if current == .idle, previous == .interacting || previous == .decelerating {
                messageScroll.followsLatest = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 60
            }
            state.setChatViewport(chatID: destination.chatID, messageID: viewportMessageID,
                followsLatest: messageScroll.followsLatest)
        }
        .onChange(of: MessageScrollSnapshot(destination: destination,
            authorizationContextID: state.sessionAuthorizationContextID,
            messageIDs: visibleMessages.map(\.id),
            ownSend: state.messageSendTarget.flatMap { $0.source.chatID == destination.chatID ? $0 : nil }),
            initial: true) { previous, current in
            // Scroll identity is local presentation; pagination and read
            // receipts always receive the current canonical Message identity.
            if let rowID = messageScroll.position.viewID(type: String.self) {
                viewportMessageID = rows.first { $0.rowID == rowID }?.message.id
            }
            let latestOutsideWindow = state.messageWindows[destination.chatID].map {
                $0.lastMessageID != visibleMessages.last?.id
            } ?? true
            if state.messageWindows[destination.chatID]?.hasLater == true, latestOutsideWindow,
               let submitted = current.ownSend, previous.ownSend?.submissionID != submitted.submissionID {
                windowAction?.cancel()
                windowAction = Task { _ = await state.loadLatestMessages(chatID: destination.chatID) }
            }
            guard let decision = messageScroll.target(for: current,
                viewportMessageID: viewportMessageID)
            else { return }
            if let previousID = previous.messageIDs.last, let currentID = current.messageIDs.last,
               previousID != currentID,
               state.messageRowID(chatID: destination.chatID, messageID: previousID) ==
                state.messageRowID(chatID: destination.chatID, messageID: currentID) {
                // Confirmation retained this exact presentation row. Its edge
                // anchor remains current without a second creation animation.
                return
            }
            // Initial positioning is layout state, not a transition from the
            // oldest row. Subsequent Send/jump actions retain their animation.
            positionHistory(decision, animated: previous != current)
        }
        .overlay(alignment: .bottomTrailing) {
            if isAccessible, let window = state.messageWindows[destination.chatID] {
                VStack(spacing: 8) {
                    if chat?.form.isLive == true && (window.unreadCursor != nil || window.catchUpMessageID.map({ !visibleMessageIDs.contains($0) }) == true) {
                        Button(localized("Catch up"), systemImage: "chevron.up.2") {
                            windowAction?.cancel()
                            messageScroll.followsLatest = false
                            windowAction = Task {
                                if let target = await state.catchUpChatMessages(chatID: destination.chatID), !Task.isCancelled {
                                    positionHistory(.focused(target))
                                }
                            }
                        }
                        .accessibilityIdentifier("chat-catch-up")
                    }
                    if window.hasLater || (!messageScroll.followsLatest &&
                        window.lastMessageID.map({ !visibleMessageIDs.contains($0) }) == true) {
                        Button(localized("Latest messages"), systemImage: "chevron.down.2") {
                            windowAction?.cancel()
                            windowAction = Task {
                                var ready = true
                                if window.hasLater { ready = await state.loadLatestMessages(chatID: destination.chatID) }
                                if ready, !Task.isCancelled {
                                    messageScroll.followsLatest = true
                                    if let target = state.messageWindows[destination.chatID]?.lastMessageID {
                                        positionHistory(.latest(target))
                                    }
                                }
                            }
                        }
                        .accessibilityIdentifier("chat-latest-messages")
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(state.isLoadingChatMessages(destination.chatID))
                .padding(12)
            }
        }
        return observingHistory(history, visibleMessageIDs: visibleMessageIDs)
    }

    private func observingHistory(_ history: some View, visibleMessageIDs: Set<String>) -> some View {
        let chatID = destination.chatID
        let authorizationContextID = state.sessionAuthorizationContextID
        let canMarkRead = chat?.form.isLive == true && scenePhase == .active &&
            isAccessible && !visibleMessageIDs.isEmpty
        let readTarget = canMarkRead
            ? state.visibleChatReadTarget(chatID: chatID, visibleIDs: visibleMessageIDs)
            : nil
        // Opening a notification updates its read flag. Keep task identity
        // stable during that update and recheck the flag before each write.
        let notificationIDs = canMarkRead ? state.activity.items.compactMap { notification -> String? in
            guard notification.kind == .message, notification.chatID == chatID,
                  let messageID = notification.messageID, visibleMessageIDs.contains(messageID)
            else { return nil }
            return notification.id
        } : []
        return history
        .alert(localized("Message unavailable"), isPresented: $replyJumpFailed) {
            Button(localized("OK"), role: .cancel) {}
        } message: { Text(localized("Couldn’t open the original message. Try again.")) }
        .task(id: ChatObservationTaskID(
            chatID: destination.chatID,
            messageID: destination.messageID,
            active: scenePhase == .active,
            sessionAuthorizationContextID: state.sessionAuthorizationContextID
        )) {
            guard scenePhase == .active else {
                state.endChatObservation(destination.chatID)
                return
            }
            guard state.isAuthenticated else { return }
            let authorizationContextID = state.sessionAuthorizationContextID
            if observedDestination != destination {
                viewportMessageID = nil
                observedDestination = destination
            }
            await state.loadMessages(chatID: destination.chatID, messageID: destination.messageID,
                viewportMessageID: messageScroll.followsLatest ? nil : viewportMessageID)
            guard state.sessionAuthorizationContextID == authorizationContextID,
                  state.isAuthenticated,
                  state.chats.contains(where: { $0.id == destination.chatID }),
                  !state.isChatUnavailable(destination.chatID)
            else { return }
            if chat?.form.isLive == true { await state.observeChat(destination.chatID, messageID: destination.messageID) }
        }
        .task(id: VisibleReadTaskID(chatID: chatID, authorizationContextID: authorizationContextID, target: readTarget)) {
            guard let messageID = readTarget, messageID != markedReadMessageID else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, authorizationContextID == state.sessionAuthorizationContextID,
                      !state.isChatUnavailable(chatID) else { return }
                try await state.markChatRead(chatID: chatID, messageID: messageID)
                guard !Task.isCancelled, authorizationContextID == state.sessionAuthorizationContextID else { return }
                markedReadMessageID = messageID
            } catch {}
        }
        .task(id: VisibleReadTaskID(chatID: chatID, authorizationContextID: authorizationContextID, target: notificationIDs)) {
            for id in notificationIDs {
                guard !Task.isCancelled, authorizationContextID == state.sessionAuthorizationContextID,
                      !state.isChatUnavailable(chatID) else { return }
                guard let notification = state.activity.items.first(where: { $0.id == id && !$0.read }) else { continue }
                await state.openNotification(notification)
            }
        }
        .task(id: "\(state.sessionAuthorizationContextID)-\(scenePhase)-\(messages.last?.id ?? "")-\(connectedPeer.map { $0.accountID + ":" + $0.memberID } ?? "")") {
            receipts = ChatReadReceipts(items: [])
            guard chat?.form.isLive == true, scenePhase == .active, isAccessible,
                  connectedPeer != nil else { return }
            do { receipts = try await state.chatReadReceipts(chatID: destination.chatID) }
            catch {}
        }
        .onChange(of: state.sessionAuthorizationContextID) {
            replyJumpTarget = nil
            windowAction?.cancel()
            viewportMessageID = nil
            visibleRowIDs = []
            markedReadMessageID = nil
        }
        .onChange(of: destination.chatID) {
            replyJumpTarget = nil
            windowAction?.cancel()
            visibleRowIDs = []
            markedReadMessageID = nil
        }
        .onDisappear { windowAction?.cancel() }
    }
}

private struct DirectConnectionControls: View {
    @Environment(AppState.self) private var state
    let chat: Chat
    var showsAccepted = false
    @State private var confirmsRemoval = false

    private var currentMemberID: MemberIdentity? { state.currentMemberIdentity }
    private var otherMemberID: MemberIdentity? {
        guard let other = chat.profileMember(currentMember: currentMemberID),
              other != currentMemberID else { return nil }
        return other
    }
    private var otherName: String {
        guard let otherMemberID else { return "this member" }
        return chat.participantMembers.first { $0.id == otherMemberID }?.displayName
            ?? "this member"
    }
    private var connectionStatus: MemberConnectionPresentation.Status {
        guard let otherMemberID else { return .unknown }
        return state.memberConnectionStatus(with: otherMemberID)
    }
    private var connection: MemberConnection? { connectionStatus.connection }

    var body: some View {
        if let currentMemberID, let otherMemberID,
           showsAccepted || connection?.status != .accepted {
            Group {
                if showsAccepted {
                    Section {
                        LabeledContent(localized("Status"), value: title(currentMemberID: currentMemberID))
                            .accessibilityIdentifier("chat-connection-status")
                        actions(currentMemberID: currentMemberID, otherMemberID: otherMemberID)
                    } footer: {
                        Text(detail)
                    }
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: connection?.status == .accepted
                            ? "person.crop.circle.badge.checkmark"
                            : "person.crop.circle.badge.plus")
                            .font(.title2)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(currentMemberID: currentMemberID))
                                .font(.subheadline.weight(.semibold))
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(Color.primary.opacity(0.72))
                        }
                        Spacer(minLength: 8)
                        actions(currentMemberID: currentMemberID, otherMemberID: otherMemberID)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .confirmationDialog(localized("Remove this connection?"), isPresented: $confirmsRemoval,
                                titleVisibility: .visible) {
                Button(localized("Remove Connection"), role: .destructive) {
                    Task { await state.removeMemberConnection(with: otherMemberID) }
                }
            } message: {
                Text(localized(otherMemberID.accountID != currentMemberID.accountID
                    ? "You can still exchange messages and calls. Shared profile details follow your privacy settings."
                    : "You can still exchange messages. Calls require a new accepted connection."))
            }
        }
    }

    private func title(currentMemberID: MemberIdentity) -> String {
        if connection?.status == .accepted { return localized("Connected with {0}", otherName) }
        if connection?.isIncoming(for: currentMemberID) == true {
            return localized("{0} wants to connect", otherName)
        }
        if connection?.status == .pending { return localized("Connection requested") }
        if connectionStatus == .unknown { return localized("Connection status unavailable") }
        return localized("Connect with {0}", otherName)
    }

    private var detail: String {
        if let currentMemberID, let otherMemberID, currentMemberID.accountID != otherMemberID.accountID {
            return localized("Connections allow profile details to be shared according to your privacy settings.")
        }
        if connection?.status == .accepted { return localized("Calls are available.") }
        if connection?.status == .pending {
            return connection?.recipient == currentMemberID
                ? localized("Accept to enable audio and video calls.")
                : localized("Waiting for {0} to accept.", otherName)
        }
        if connectionStatus == .unknown { return localized("Pull to refresh and try again.") }
        return localized("Connect to enable audio and video calls.")
    }

    @ViewBuilder
    private func actions(currentMemberID: MemberIdentity, otherMemberID: MemberIdentity) -> some View {
        let updating = state.personalPresentation.memberConnections.isUpdating(otherMemberID)
        if connection?.status == .accepted {
            Button(localized("Remove Connection"), role: .destructive) { confirmsRemoval = true }
            .disabled(updating)
        } else if connection?.isIncoming(for: currentMemberID) == true {
            HStack(spacing: 8) {
                Button(localized("Accept Connection"), systemImage: "checkmark") {
                    Task { await state.acceptMemberConnection(with: otherMemberID) }
                }
                .labelStyle(.iconOnly)
                .basstokProminentButton()
                .controlSize(.large)
                .accessibilityIdentifier("accept-connection")
                Menu {
                    Button(localized("Decline request"), systemImage: "xmark", role: .destructive) {
                        Task { await state.removeMemberConnection(with: otherMemberID) }
                    }
                } label: {
                    SwiftUI.Label(localized("Connection options"), systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
            }
            .disabled(updating)
        } else if connection?.status == .pending {
            Menu {
                Button(localized("Withdraw request"), role: .destructive) {
                    Task { await state.removeMemberConnection(with: otherMemberID) }
                }
            } label: {
                SwiftUI.Label(localized("Connection options"), systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
            }
            .disabled(updating)
        } else if connectionStatus == .absent {
            Button(localized("Connect")) {
                Task { await state.requestMemberConnection(with: otherMemberID) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            .accessibilityIdentifier("request-connection")
            .disabled(updating)
        }
    }
}

private struct ChatFilesView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let chatID: ChatLocator
    @State private var photoEditing = MediaLibraryEditing()
    @State private var showsFileImporter = false
    @State private var capture: AttachmentCapture?
    @State private var isUploading = false
    @State private var files = ChatAssetWindow()
    private enum FilesReadState { case loading, ready, failed }
    @State private var filesReadState: FilesReadState = .loading
    @State private var filesReadID = UUID()
    @State private var filesVisible = false
    @State private var filesViewID = UUID()

    private var chat: Chat? { state.chats.first { $0.id == chatID } }
    private var canRemove: Bool { chat?.form.isLive == true && state.currentMemberIdentity != nil && chat?.createdBy == state.currentMemberIdentity }

    var body: some View {
        ZStack {
            Group {
                if !files.items.isEmpty || files.nextCursor != nil {
                    List {
                        if files.hasNewerFiles {
                            Button(localized("Show newest")) { Task { await loadFiles(replacing: true) } }
                                .disabled(filesReadState == .loading)
                                .accessibilityIdentifier("chat-files-newest")
                        }
                        ForEach(files.items) { asset in
                            AttachmentLabel(reference: .init(id: asset.id), metadata: asset)
                                .swipeActions(edge: .trailing) {
                                    if canRemove {
                                        Button(localized("Remove"), role: .destructive) {
                                            Task {
                                                let scope = state.personalPresentationScope
                                                let viewID = filesViewID
                                                if await state.removeSharedChatAsset(id: asset.id, chatID: chatID),
                                                   filesVisible, viewID == filesViewID,
                                                   scope == state.personalPresentationScope {
                                                    files.remove(id: asset.id)
                                                }
                                            }
                                        }
                                    }
                                }
                        }
                        if filesReadState == .failed {
                            Button(localized("Try again")) { Task { await loadFiles(replacing: files.nextCursor == nil) } }
                                .accessibilityIdentifier("chat-files-retry")
                        } else if files.nextCursor != nil {
                            Button(localized("Earlier files")) { Task { await loadFiles(replacing: false) } }
                                .disabled(filesReadState == .loading)
                                .accessibilityIdentifier("chat-files-earlier")
                        }
                    }
                    .refreshable { await loadFiles(replacing: true) }
                } else if filesReadState == .loading {
                    ProgressView()
                } else if filesReadState == .failed {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("Files unavailable"), systemImage: "paperclip")
                    } actions: {
                        Button(localized("Try again")) { Task { await loadFiles(replacing: true) } }
                            .accessibilityIdentifier("chat-files-retry")
                    }
                } else {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("No shared files"), systemImage: "paperclip")
                    } description: {
                        Text(localized("Files shared here stay easy for everyone in this chat to find."))
                            .foregroundStyle(Color.primary.opacity(0.72))
                    }
                }
            }
            .navigationTitle(localized("Shared Files"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if chat?.form.isLive == true { ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { photoEditing.choose(state: state) } label: {
                            SwiftUI.Label(localized("Photo"), systemImage: "photo")
                        }
                        Button {
                            showsFileImporter = true
                        } label: {
                            SwiftUI.Label(localized("File"), systemImage: "doc")
                        }
                        CameraMovieButton(capture: $capture)
                        AudioAttachmentButton(capture: $capture)
                    } label: {
                        SwiftUI.Label(localized("Share a File"), systemImage: "plus")
                    }
                    .disabled(isUploading)
                } }
            }
            .fileImporter(
                isPresented: $showsFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case let .success(urls) = result,
                      let url = urls.first else { return }
                if photoEditing.selectFile(url, state: state) { return }
                Task {
                    if let attachment = await state.prepareFileAttachment(
                        url, scope: .chat(chatID)
                    ) {
                        upload(attachment)
                    }
                }
            }
            .sheet(item: $capture) { kind in
                AttachmentCaptureSheet(kind: kind, scope: .chat(chatID)) { upload($0) }
            }
            .modifier(AttachmentMediaEditor(editor: photoEditing, scope: .chat(chatID)) { attachment, original in
                guard original == nil else {
                    Task { await state.discardStagedAttachment(attachment, scope: .chat(chatID)) }; return
                }
                upload(attachment)
            })
        }
        .task(id: filesViewID) {
            if filesVisible {
                await loadFiles(replacing: true)
            }
        }
        .onAppear { filesVisible = true; filesViewID = UUID() }
        .onChange(of: state.personalPresentationScope) { clearFiles() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { clearFiles() }
        }
        .onChange(of: state.isChatUnavailable(chatID)) { _, unavailable in
            if unavailable { clearFiles(); dismiss() }
        }
        .onDisappear { filesVisible = false; clearFiles() }
        .modifier(MediaEditingWorkspace())
    }

    private func upload(_ attachment: UploadAttachment) {
        guard chat?.form.isLive == true, !isUploading else { return }
        let fence = state.presentationPublicationFence()
        let viewID = filesViewID
        isUploading = true
        Task {
            guard filesVisible, viewID == filesViewID, state.canPublishPresentation(fence) else { return }
            if await state.addSharedChatAsset(attachment, chatID: chatID) {
                guard filesVisible, viewID == filesViewID, state.canPublishPresentation(fence) else { return }
                await loadFiles(replacing: true)
            }
            if filesVisible, viewID == filesViewID, state.canPublishPresentation(fence) { isUploading = false }
        }
    }

    private func clearFiles() {
        files = ChatAssetWindow(); filesReadState = .loading; filesReadID = UUID(); isUploading = false
        filesViewID = UUID()
    }

    private func loadFiles(replacing: Bool) async {
        let scope = state.personalPresentationScope
        let viewID = filesViewID
        let cursor = replacing ? nil : files.nextCursor
        guard replacing || cursor != nil else { return }
        let readID = UUID()
        filesReadID = readID
        filesReadState = .loading
        do {
            let page = try await state.sharedChatAssets(chatID: chatID, cursor: cursor)
            guard !Task.isCancelled, filesVisible, viewID == filesViewID, readID == filesReadID,
                  scope == state.personalPresentationScope else { return }
            if replacing { files.replace(with: page) }
            else { try files.append(page) }
            filesReadState = .ready
        } catch is CancellationError {
        } catch {
            if filesVisible, viewID == filesViewID, readID == filesReadID, scope == state.personalPresentationScope {
                filesReadState = .failed
            }
        }
    }

}

// A native selection and review destination;
// only deliberate Send enters the existing exact-retry Message outbox.
private struct MessageForwardView: View {
    @Environment(AppState.self) private var state
    let source: MessageForwardSource
    let scope: PersonalPresentation.Scope
    let available: () -> Bool
    let close: () -> Void
    @State private var original: Message?
    @State private var destinations: [Chat] = []
    @State private var selected: Chat?
    @State private var nextOffset: UInt64?
    @State private var offset: UInt64 = 0
    @State private var loading = true
    @State private var failed = false
    @State private var requestID = UUID()
    @State private var submitted = false

    var body: some View {
        VStack(spacing: 0) {
            if available() {
                HStack(alignment: .firstTextBaseline) {
                    Text(localized("To:")).foregroundStyle(.secondary)
                    if let selected {
                        Button { self.selected = nil } label: {
                            Text(selected.displayTitle(currentMember: state.currentMemberIdentity))
                        }
                        .accessibilityIdentifier("forward-destination")
                        .accessibilityHint(localized("Change recipient"))
                    } else {
                        Text(localized("Choose a chat")).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding()
                Divider()
            }
            forwardContent
            if available(), let selected, let original {
                HStack {
                    Spacer()
                    Button {
                        guard !submitted, available(), scope == state.personalPresentationScope,
                              !state.isChatUnavailable(source.chat), !state.isChatUnavailable(selected.id) else { close(); return }
                        submitted = true
                        // The selected page is an authorized, bounded Chat read. Retain
                        // this destination in the normal cache so its pending row works.
                        if !state.chats.contains(where: { $0.id == selected.id }) { state.chats.append(selected) }
                        let sendingScope = state.personalPresentationScope
                        close()
                        Task {
                            guard sendingScope == state.personalPresentationScope else { return }
                            await state.sendMessage(body: original.body, chatID: selected.id,
                                location: original.location, forwardFrom: source)
                        }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.largeTitle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(localized("Send"))
                    .accessibilityIdentifier("send-forward")
                    .disabled(submitted)
                }
                .padding(.horizontal).padding(.vertical, 8)
                .background(.bar)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .navigationTitle(localized("Forward"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: requestID) { await load(offset: offset) }
        .onChange(of: state.personalPresentationScope) { close() }
        .onChange(of: state.selectedTab) { close() }
        .onChange(of: state.isChatUnavailable(source.chat)) { if $1 { close() } }
    }

    @ViewBuilder private var forwardContent: some View {
        if !available() {
            ContentUnavailableView(localized("Message unavailable"), systemImage: "lock")
        } else if selected != nil, let original {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(localized("Forwarded message")).font(.caption).foregroundStyle(.secondary)
                    if !original.body.isEmpty { Text(memberMarkdown(original.body, baseURL: state.connection?.baseURL)) }
                    ForEach(original.assets, id: \.id) { reference in
                        AttachmentLabel(reference: reference, autoPlayVideo: false)
                            .environment(\.assetMessageSource, MessageAssetSource(chatID: source.chat, messageID: source.messageID))
                    }
                    if let location = original.location { MessageLocationCard(location: location) }
                    Text(localized("This message is forwarded unchanged."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .accessibilityIdentifier("forward-preview")
        } else if loading {
            ProgressView(localized("Loading message…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if failed {
            ContentUnavailableView {
                SwiftUI.Label(localized("Message unavailable"), systemImage: "bubble.left")
            } description: {
                Text(localized("Couldn’t load this message and its recipients."))
            } actions: {
                Button(localized("Try again")) { requestID = UUID() }
            }
        } else {
            List {
                ForEach(destinations) { chat in
                    Button {
                        selected = chat
                    } label: {
                        Text(chat.displayTitle(currentMember: state.currentMemberIdentity))
                            .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("forward-recipient-" + chat.chatID)
                }
                if destinations.isEmpty { Text(localized("No available chats")).foregroundStyle(.secondary) }
                if let nextOffset {
                    Button(localized("More chats")) { offset = nextOffset; requestID = UUID() }
                }
                if offset != 0 {
                    Button(localized("Back to first chats")) { offset = 0; requestID = UUID() }
                }
            }
            .listStyle(.plain)
            .accessibilityIdentifier("forward-recipients")
        }
    }

    private func load(offset: UInt64) async {
        guard available(), !Task.isCancelled else { return }
        let attempt = requestID
        loading = true; failed = false; selected = nil
        defer { if requestID == attempt, available() { loading = false } }
        do {
            let value = try await state.replyTarget(chatID: source.chat, target: MessageReplyTarget(messageID: source.messageID))
            guard !Task.isCancelled, requestID == attempt, available() else { return }
            let page = try await state.forwardingChats(offset: offset)
            guard !Task.isCancelled, requestID == attempt, available(), scope == state.personalPresentationScope else { return }
            original = value
            destinations = page.items.filter { $0.form.isLive && !state.isChatUnavailable($0.id) &&
                $0.participants.contains { $0.member == state.currentMemberIdentity } }
            nextOffset = page.nextOffset; self.offset = offset
        } catch {
            guard !Task.isCancelled, requestID == attempt, available(), scope == state.personalPresentationScope else { return }
            failed = true
        }
    }
}


// Presentation only. Native Messages and source private replies keep their own
// identities, authorized actions, media, drafts and delivery state.
struct MessageBubbleRow<Author: View, Content: View>: View {
    let isOutgoing: Bool
    @ViewBuilder var author: Author
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if isOutgoing { Spacer(minLength: 54) }
            if !isOutgoing { author }
            content
            if !isOutgoing { Spacer(minLength: 54) }
        }
    }
}

struct MessageSenderCaption<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .font(.caption)
            .foregroundStyle(Color.primary.opacity(0.72))
            .padding(.horizontal, 4)
    }
}

struct MessageBubbleBody<Content: View>: View {
    let isOutgoing: Bool
    @ViewBuilder var content: Content

    var body: some View {
        content
            .font(.body)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(isOutgoing ? .white : .primary)
            .tint(isOutgoing ? .white : .accentColor)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(
                isOutgoing
                    ? AnyShapeStyle(Color(uiColor: .systemBlue))
                    : AnyShapeStyle(.quaternary),
                in: RoundedRectangle(cornerRadius: 18)
            )
    }
}

// One attachment identity and view across local preparation, outbox admission and
// commit. Only committed references may ask the server for metadata/playback.
private struct MessageAttachment: View {
    let chatID: ChatLocator
    let messageID: String
    let assetID: String
    let outgoing: Bool
    let pending: Bool
    let initialAudio: MessageAudioPresentation?
    let audioNamespace: Namespace.ID
    let audioGeometryID: UUID?
    @Binding var audioSelected: Bool
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var retained: AppState.PendingMessageMedia?
    @State private var thumbnail: CGImage?
    @State private var waveform: AudioMessageWaveform?
    @State private var audioDuration: Double?
    @State private var metadata: Asset?
    @State private var attachmentUnavailable = false
    @State private var initialAudioInvalidated = false
    @State private var readFence: AppState.PresentationPublicationFence?
    @State private var controller: AssetPlaybackController?
    @State private var playbackTask: Task<Void, Never>?
    @State private var playbackRequest = UUID()

    private var source: MessageAssetSource { .init(chatID: chatID, messageID: messageID) }
    private var known: AppState.PendingMessageMedia? {
        guard !state.isChatUnavailable(chatID) else { return nil }
        return state.messageAttachmentPresentation(chatID: chatID, messageID: messageID, assetID: assetID) ??
            (readFence == state.presentationPublicationFence() ? retained : nil)
    }
    private var asset: Asset? { pending ? nil : metadata }
    private var isImported: Bool { state.chats.first(where: { $0.id == chatID })?.form.imported != nil }
    private var audioWasRetired: Bool {
        !pending && state.isMessageAssetUnavailable(assetID: assetID, source: source)
    }
    private var readIdentity: AssetReadIdentity {
        .init(publication: state.presentationPublicationFence(),
            locator: state.assetKey(assetID, messageSource: source), invalidation: state.assetReadRevision,
            revision: pending ? (known?.isPrepared == true ? 1 : 0) : 2)
    }

    var body: some View {
        let media = known
        let savedAudio = initialAudioInvalidated ? nil : initialAudio.flatMap { metadata == nil || $0.sha256 == metadata?.sha256 ? $0 : nil }
        let mediaType = asset?.mediaType ?? media?.attachment.mediaType ?? (savedAudio != nil ? "audio/" : nil)
        let fence = state.presentationPublicationFence()
        let canPresent = !state.isChatUnavailable(chatID) && !attachmentUnavailable && !audioWasRetired &&
            (readFence == nil || readFence == fence)
        // An ID-only reference has no type yet. Reserve a neutral attachment
        // footprint so zero-height rows cannot mount the whole lazy window or
        // reflow its audio rows as metadata arrives. No file or peaks are invented.
        ZStack(alignment: .leading) {
            Color.clear.frame(width: canPresent && mediaType == nil ? 272 : 1,
                height: canPresent && mediaType == nil ? 64 : 1).accessibilityHidden(true)
            if canPresent {
                if let asset, isImported, state.isCurrentImportedCustodyAttachment(asset, source: source, fence: fence) {
                    CustodyAttachmentButton(name: asset.name, mediaType: asset.mediaType, identifier: assetID,
                                            isCurrent: {
                        state.isCurrentImportedCustodyAttachment(asset, source: source, fence: fence)
                    }, prepare: {
                        try await state.prepareImportedCustodyAttachment(asset, source: source, fence: fence)
                    })
                } else if !isImported, mediaType?.hasPrefix("audio/") == true,
                   (asset?.size ?? 0) <= UInt64(AudioMessageWaveform.maximumBytes) {
                    AudioMessagePlayback(controller: controller, outgoing: outgoing,
                        geometry: audioGeometryID.map { (audioNamespace, $0) },
                        waveform: waveform ?? media?.waveform ?? savedAudio?.waveform,
                        duration: audioDuration ?? savedAudio?.duration,
                        play: toggleAudio)
                } else if let asset, !isImported {
                    AttachmentLabel(reference: .init(id: assetID), autoPlayVideo: true,
                        metadata: asset, audioMessageIsOutgoing: outgoing)
                        .environment(\.assetMessageSource, source)
                } else if let media {
                    if media.attachment.mediaType.hasPrefix("image/") {
                        if let image = thumbnail ?? media.attachment.data.flatMap({ attachmentThumbnail($0) }) {
                            Image(image, scale: 1, label: Text(media.attachment.name)).resizable().scaledToFit()
                                .frame(maxWidth: 560, maxHeight: 320).clipShape(RoundedRectangle(cornerRadius: 12))
                                .accessibilityIdentifier("pending-image-" + assetID)
                        }
                    } else {
                        SwiftUI.Label(media.attachment.name, systemImage: "paperclip")
                            .font(.subheadline).padding(12)
                    }
                }
            }
        }
        .task(id: readIdentity) {
            let identity = readIdentity
            if readFence != fence { retained = nil; thumbnail = nil; waveform = nil; audioDuration = nil; metadata = nil }
            readFence = fence
            if pending { await state.restorePendingMessageAttachments(chatID: chatID, messageID: messageID) }
            guard !Task.isCancelled, state.canPublishPresentation(fence), !state.isChatUnavailable(chatID) else { return }
            if let value = known {
                retained = value
                if waveform == nil { waveform = value.waveform }
                if thumbnail == nil, value.attachment.mediaType.hasPrefix("image/") {
                    let attachment = value.attachment
                    let image = await Task.detached(priority: .utility) {
                        if let data = attachment.data { return attachmentThumbnail(data) }
                        guard let file = attachment.fileURL,
                              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                              attributes[.type] as? FileAttributeType == .typeRegular,
                              let bytes = attributes[.size] as? NSNumber,
                              bytes.intValue > 0, bytes.intValue <= 8 * 1024 * 1024,
                              let data = try? Data(contentsOf: file) else { return nil as CGImage? }
                        return attachmentThumbnail(data)
                    }.value
                    guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence) else { return }
                    thumbnail = image
                }
            }
            guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence) else { return }
            if pending {
                if waveform?.peaks.isEmpty != false, let media = known, media.isPrepared,
                   media.attachment.mediaType.hasPrefix("audio/"), let file = media.attachment.fileURL {
                    let decoding = Task.detached(priority: .utility) { try AudioMessageWaveform.file(file) }
                    let value = try? await withTaskCancellationHandler { try await decoding.value }
                        onCancel: { decoding.cancel() }
                    guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence),
                          !state.isChatUnavailable(chatID) else { return }
                    if let value { waveform = value; audioDuration = value.duration }
                }
                return
            }
            if state.assetMetadata(assetID, messageSource: source) == nil {
                await state.loadAsset(id: assetID, messageSource: source)
            }
            guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence) else { return }
            if let current = state.assetMetadata(assetID, messageSource: source) {
                if let metadata, metadata.sha256 != current.sha256 { waveform = nil; audioDuration = nil }
                metadata = current
                attachmentUnavailable = false
            } else if state.messageAudioPresentation(assetID: assetID, source: source) == nil {
                metadata = nil; waveform = nil; audioDuration = nil
                attachmentUnavailable = true
                releaseAudioPlayback()
            }
            guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence),
                  !isImported, let asset = self.asset, asset.mediaType.hasPrefix("audio/"),
                  asset.size <= UInt64(AudioMessageWaveform.maximumBytes) else { return }
            state.retainMessageAudio(asset, source: source, duration: audioDuration, waveform: waveform)
            if let saved = state.messageAudioPresentation(assetID: assetID, source: source) {
                waveform = saved.waveform ?? waveform; audioDuration = saved.duration ?? audioDuration
            }
            // Ordinary history needs duration, not a download and full PCM
            // decode for every lazily mounted row. Captured peaks stay local;
            // received peaks come from the one deliberately selected player.
            if waveform?.peaks.isEmpty != false {
                let duration = await state.loadMessageAudioDuration(for: asset, source: source)
                guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence) else { return }
                audioDuration = duration
            }
        }
        .onChange(of: audioSelected) { _, selected in
            if !selected { releaseAudioPlayback() }
        }
        .onChange(of: controller?.waveform) { _, value in if let value { waveform = value } }
        .onChange(of: readIdentity) { old, new in
            if audioWasRetired {
                attachmentUnavailable = true; initialAudioInvalidated = true
                retained = nil; metadata = nil; waveform = nil; audioDuration = nil; thumbnail = nil
                releaseAudioPlayback()
            }
            // Staging replaces a borrowed URL with the outbox URL, not the
            // recorded clip. Keep an already prepared local player in place.
            if old.publication == new.publication, old.locator == new.locator,
               (old.revision == new.revision || (old.revision < 2 && new.revision < 2)) { return }
            playbackTask?.cancel(); playbackTask = nil
            playbackRequest = UUID()
            controller?.stop(); controller = nil
            if old.publication != new.publication { retained = nil; waveform = nil; audioDuration = nil; thumbnail = nil; metadata = nil; attachmentUnavailable = false; initialAudioInvalidated = true; readFence = nil }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { controller?.player.pause() } }
        .onDisappear { releaseAudioPlayback() }
    }

    private func releaseAudioPlayback() {
        playbackTask?.cancel(); playbackTask = nil
        playbackRequest = UUID()
        controller?.stop(); controller = nil
    }

    private func toggleAudio(at time: Double?) {
        if let controller {
            if let time { controller.seekAudio(to: time) }
            controller.toggleAudio(); return
        }
        guard playbackTask == nil, scenePhase == .active, !state.isChatUnavailable(chatID) else { return }
        audioSelected = true
        let identity = readIdentity, fence = state.presentationPublicationFence()
        let request = UUID()
        playbackRequest = request
        playbackTask = Task {
            defer { if playbackRequest == request { playbackTask = nil } }
            let prepared: AssetPlaybackController?
            if pending, let media = known, media.isPrepared, let file = media.attachment.fileURL {
                prepared = AssetPlaybackController(localAudioURL: file, waveform: waveform ?? media.waveform) { [weak state] in
                    guard let state else { return false }
                    return state.canPublishPresentation(fence) && !state.isChatUnavailable(chatID) &&
                        state.pendingMutationIDs.contains(messageID)
                }
            } else if !pending, let asset {
                prepared = try? await state.playbackController(for: asset, messageSource: source)
            } else { return }
            guard !Task.isCancelled, playbackRequest == request, identity == readIdentity, scenePhase == .active,
                  state.canPublishPresentation(fence), !state.isChatUnavailable(chatID) else {
                prepared?.stop(); return
            }
            if !pending {
                guard let current = state.assetMetadata(assetID, messageSource: source) else { prepared?.stop(); return }
                if metadata?.sha256 != current.sha256 {
                    waveform = nil; audioDuration = nil
                    state.retainMessageAudio(current, source: source)
                }
                metadata = current
            }
            prepared?.seedWaveform(waveform)
            controller = prepared
            if let time { prepared?.seekAudio(to: time) }
            prepared?.toggleAudio()
            await prepared?.prepareWaveform()
            guard !Task.isCancelled, playbackRequest == request, identity == readIdentity,
                  state.canPublishPresentation(fence), !state.isChatUnavailable(chatID),
                  let value = prepared?.waveform else { return }
            waveform = value; audioDuration = value.duration
            if !pending, let asset = state.assetMetadata(assetID, messageSource: source) {
                metadata = asset
                state.retainMessageAudio(asset, source: source, waveform: value)
            }
        }
    }
}

private struct MessageBubble: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    let message: Message
    let chatID: ChatLocator
    let isCurrentMember: Bool
    let senderName: String?
    let pending: Bool
    let failed: Bool
    let audioNamespace: Namespace.ID
    let audioTransition: (attachmentID: String, id: UUID)?
    @Binding var selectedAudioAttachment: String?
    var read = false
    var readOnly = false
    let openForward: () -> Void
    let openReactions: () -> Void
    let openReport: ((String) -> Void)?
    var jumpToReply: (String) -> Void = { _ in }
    @State private var changingReaction = false
    private var exactTime: String? {
        guard !readOnly, let date = message.createdAt?.basstokDate else { return nil }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }

    var body: some View {
        MessageBubbleRow(isOutgoing: isCurrentMember) {
            // The Chat supplies a caption for group authors. Only an exact
            // local Member may use its existing authorized photo loader.
            if let senderName, let author = message.author, message.deletedAt == nil {
                if let memberID = state.localMemberID(author) {
                    MemberAvatar(name: senderName, memberID: memberID, size: 28, fallback: .illustrated)
                } else {
                    AvatarView(name: senderName, identity: "member:" + author.accountID + ":" + author.memberID,
                        size: 28, fallback: .illustrated)
                }
            }
        } content: {
            VStack(alignment: isCurrentMember ? .trailing : .leading, spacing: 4) {
                if !isCurrentMember, let senderName {
                    MessageSenderCaption {
                        Text(senderName).accessibilityIdentifier("message-sender-\(message.id)")
                    }
                }
                if let label = message.authorship.sourceLabel {
                    Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("message-source-speaker-" + message.id)
                }
                // Retained payload must not render.
                if message.deletedAt != nil {
                    Text(localized("Message deleted")).font(.subheadline).italic().foregroundStyle(.secondary)
                } else {
                    if message.forwarded {
                        SwiftUI.Label(localized("Forwarded"), systemImage: "arrowshape.turn.up.right")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("message-forwarded-" + message.id)
                    }
                    if let reply = message.replyTo {
                        if let quotation = reply.quotation {
                            Button { jumpToReply(quotation.messageID) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: state.chats.first { $0.id == chatID }?.participantMembers
                                        .first { $0.id == quotation.author }?.displayName ?? localized("Reply"))
                                        .font(.caption.weight(.semibold))
                                    Text(verbatim: quotation.text).font(.subheadline).lineLimit(3)
                                }
                                .padding(10).frame(maxWidth: 260, alignment: .leading)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(localized("Show original message") + ": " + quotation.text)
                            .accessibilityIdentifier("message-reply-" + message.id)
                        } else {
                            Text(localized("Original message unavailable")).font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("message-reply-unavailable-" + message.id)
                        }
                    }
                    if !message.body.isEmpty || message.sms != nil || message.sip != nil || message.fax != nil {
                        MessageBubbleBody(isOutgoing: isCurrentMember) {
                            VStack(alignment: .leading, spacing: 4) {
                                if let fax = message.fax {
                                    Text(localized(fax.direction == .incoming ? "External fax" : "Fax"))
                                        .font(.caption.weight(.semibold))
                                    Text(verbatim: fax.direction == .incoming ? fax.from : localized("To: {0}", fax.to))
                                        .font(.caption)
                                    if fax.direction == .outgoing {
                                        Text(localized("From: {0}", fax.from)).font(.caption)
                                    }
                                    Text(localized("Pages: {0}", String(fax.pages))).font(.caption)
                                    Text(faxStatusText(fax.status)).font(.caption)
                                }
                                if let sip = message.sip {
                                    Text(localized("External account text"))
                                        .font(.caption.weight(.semibold))
                                    Text(verbatim: sip.direction == .incoming ? sip.from : localized("To: {0}", sip.to))
                                        .font(.caption)
                                    Text(callingTextStatus(sip.status)).font(.caption)
                                }
                                if let sms = message.sms {
                                    Text(localized(sms.direction == .incoming ? "External text message" : "Text message"))
                                        .font(.caption.weight(.semibold))
                                    Text(verbatim: sms.direction == .incoming ? sms.from : localized("To: {0}", sms.to))
                                        .font(.caption)
                                    Text(smsStatusText(sms.status)).font(.caption)
                                }
                                if let sip = message.sip {
                                    Text(verbatim: sip.text)
                                } else if let sms = message.sms {
                                    Text(verbatim: sms.text)
                                } else if !message.body.isEmpty {
                                    Text(memberMarkdown(message.body, baseURL: state.connection?.baseURL))
                                }
                            }
                        }
                        .accessibilityIdentifier("message-body-\(message.id)")
                    }
                    if !message.assets.isEmpty {
                        ForEach(message.assets.map { reference in
                            (reference: reference, rowID: state.messageAttachmentRowID(
                                chatID: chatID, messageID: message.id, assetID: reference.id))
                        }, id: \.rowID) { entry in
                            MessageAttachment(chatID: chatID, messageID: message.id, assetID: entry.reference.id,
                                outgoing: isCurrentMember, pending: pending,
                                initialAudio: state.messageAudioPresentation(assetID: entry.reference.id,
                                    source: .init(chatID: chatID, messageID: message.id)),
                                audioNamespace: audioNamespace,
                                audioGeometryID: audioTransition.flatMap { $0.attachmentID == entry.rowID ? $0.id : nil },
                                audioSelected: Binding(get: { selectedAudioAttachment == entry.rowID }, set: { selected in
                                    if selected { selectedAudioAttachment = entry.rowID }
                                    else if selectedAudioAttachment == entry.rowID { selectedAudioAttachment = nil }
                                }))
                        }
                    }
                    if let location = message.location { MessageLocationCard(location: location) }
                    if !readOnly, let summary = message.reactionSummary, summary.totalCount > 0, message.deletedAt == nil {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                            : AnyLayout(HStackLayout(spacing: 6))
                        layout {
                            ForEach(ReactionKind.allCases.filter { summary.count($0) > 0 }, id: \.self) { kind in
                                Button(action: openReactions) {
                                    Text("\(kind.emoji) \(summary.count(kind))")
                                        .font(.caption)
                                        .padding(.horizontal, 8).padding(.vertical, 5)
                                        .background(summary.memberReaction == kind ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.1), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(localized("{0}: {1} reactions", localized(kind.rawValue), String(summary.count(kind))))
                                .accessibilityIdentifier("message-reaction-\(message.id)-\(kind.rawValue)")
                            }
                        }
                    }
                }
                if let attribution = message.attribution {
                    Text(localized("via {0}", attribution))
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .padding(.horizontal, 4)
                }
                if let source = message.authorship.source, let time = source.sourceTime {
                    Text(verbatim: time).font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(localized("Time from export: {0}", time))
                        .accessibilityIdentifier("message-source-time-" + message.id)
                } else if readOnly, let date = message.createdAt?.basstokDate {
                    Text(date, style: .time).font(.caption2).foregroundStyle(.secondary)
                }
                if message.deletedAt == nil {
                    if read {
                        Text(localized("Read")).font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("message-read-" + message.id)
                    }
                    if pending && failed { PendingMark(failed: true) }
                }

            }
            .accessibilityElement(children: message.deletedAt != nil || (message.replyTo == nil && message.location == nil && (message.reactionSummary?.totalCount ?? 0) == 0) ? .combine : .contain)
            .accessibilityValue(exactTime ?? "")
            .accessibilityIdentifier("message-\(message.id)")
            .contextMenu {
                if message.deletedAt == nil {
                    if let exactTime {
                        Section {
                            Text(verbatim: exactTime).accessibilityIdentifier("message-exact-time-" + message.id)
                        }
                    }
                    if !readOnly, !pending, message.canReply {
                        Button(localized("Forward"), systemImage: "arrowshape.turn.up.right", action: openForward)
                            .accessibilityIdentifier("forward-message")
                    }
                    if !readOnly, !pending, message.canReply {
                        Button(localized("Reply"), systemImage: "arrowshape.turn.up.left") {
                            guard let member = state.currentMemberIdentity else { return }
                            let buffers = state.personalPresentation.chatEditingBuffers
                            let context = buffers.context(scope: state.personalPresentationScope, member: member, chatID: chatID)
                            buffers.selectReply(MessageReplyTarget(messageID: message.id), for: context)
                        }
                        .accessibilityIdentifier("reply-to-message")
                    }
                    if !pending, let text = messageSharingText(message, baseURL: state.connection?.baseURL) {
                        Button(localized("Copy"), systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = text
                        }
                        ShareLink(item: text) {
                            SwiftUI.Label(localized("Share text"), systemImage: "square.and.arrow.up")
                        }
                        Divider()
                    }
                    if !readOnly, !pending, message.deletedAt == nil {
                        ForEach(ReactionKind.allCases, id: \.self) { kind in
                            Button("\(kind.emoji) \(localized(kind.rawValue))") { changeReaction(kind) }
                                .disabled(changingReaction)
                        }
                        if message.reactionSummary?.memberReaction != nil {
                            Button(localized("Remove reaction"), systemImage: "minus.circle") { changeReaction(nil) }
                                .disabled(changingReaction)
                        }
                        Divider()
                    }
                    if !readOnly, !pending, message.canDelete(currentMember: state.currentMemberIdentity) {
                        Button(localized("Delete message"), systemImage: "trash", role: .destructive) {
                            Task { await state.deleteMessage(chatID: chatID, messageID: message.id) }
                        }
                    }
                    if !readOnly, !isCurrentMember {
                        if !pending, let openReport {
                            Button(localized("Report Message"), systemImage: "exclamationmark.bubble") {
                                openReport(message.id)
                            }.accessibilityIdentifier("report-message")
                        }
                        if let memberID = message.author {
                            Button(localized("Block Member"), role: .destructive) {
                                Task { await state.blockMember(id: memberID) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func changeReaction(_ kind: ReactionKind?) {
        guard !changingReaction else { return }
        changingReaction = true
        Task {
            await state.setMessageReaction(chatID: chatID, messageID: message.id, kind: kind)
            changingReaction = false
        }
    }
}

private struct MessageReactionsView: View {
    @Environment(AppState.self) private var state
    let chatID: ChatLocator
    let messageID: String
    let available: () -> Bool
    let close: () -> Void
    @State private var requestID = UUID()
    @State private var people: [MessageReactionPerson] = []
    @State private var loading = true
    @State private var failed = false
    @State private var loadedScope: MessageReadScope?
    private var readScope: MessageReadScope { MessageReadScope(state: state) }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Group {
                if !available() || !state.isAuthenticated || state.isChatUnavailable(chatID) {
                    Text(localized("Chat unavailable")).foregroundStyle(.secondary)
                } else if loading || loadedScope != readScope {
                    ProgressView().accessibilityIdentifier("message-reactions-loading")
                } else if failed {
                    HStack {
                        SwiftUI.Label(localized("Reactions unavailable"), systemImage: "exclamationmark.bubble")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(localized("Try again")) { requestID = UUID() }
                    }
                } else {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 20) {
                            if people.isEmpty { Text(localized("No reactions")).foregroundStyle(.secondary) }
                            ForEach(people) { person in
                                VStack(spacing: 4) {
                                    Text(verbatim: person.kind.emoji).font(.title2)
                                        .accessibilityLabel(localized(person.kind.rawValue))
                                    Text(verbatim: name(person.member))
                                    if let attribution = person.attribution {
                                        Text(localized("via {0}", attribution)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .accessibilityIdentifier("message-reactions-people")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: close) {
                SwiftUI.Label(localized("Close reactions"), systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.body).foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("close-message-reactions")
        }
        .font(.subheadline)
        .padding(.horizontal).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message-reactions-panel")
        .task(id: requestID) { await load() }
    }

    private func name(_ id: MemberIdentity) -> String {
        if id == state.currentMemberIdentity { return localized("You") }
        return state.chats.first(where: { $0.id == chatID })?.participantMembers.first(where: { $0.id == id })?.displayName ?? localized("Member")
    }

    private func load() async {
        guard available(), !Task.isCancelled else { return }
        let scope = readScope, attempt = requestID
        loading = true
        failed = false
        people = []
        do {
            let result = try await state.messageReactions(chatID: chatID, messageID: messageID)
            guard !Task.isCancelled, available(), requestID == attempt, scope == readScope else { return }
            people = result
        } catch {
            guard !Task.isCancelled, available(), requestID == attempt, scope == readScope else { return }
            failed = !(error is CancellationError)
        }
        loadedScope = scope
        loading = false
    }
}

struct BoundedMemberSearchInput: Equatable, Hashable {
    static let maximumBytes = maximumMemberSearchQueryBytes

    let text: String
    let isTooLong: Bool

    init(_ proposed: String) {
        // The API trims only ordinary ASCII whitespace. Retain an owned,
        // bounded display value without cutting a Unicode grapheme.
        let trimmed = trimmedMemberSearchQuery(proposed)
        let maximumBytes = trimmed.hasPrefix("https://") ? 2048 : Self.maximumBytes
        var text = ""
        text.reserveCapacity(maximumBytes)
        var retainedBytes = 0
        var isTooLong = false
        for character in trimmed {
            let characterBytes = String(character).utf8.count
            guard retainedBytes + characterBytes <= maximumBytes else {
                isTooLong = true
                break
            }
            text.append(character)
            retainedBytes += characterBytes
        }
        self.text = text
        self.isTooLong = isTooLong
    }
}

@MainActor
@Observable
final class MemberSearchState {
    typealias Loader = @MainActor @Sendable (
        _ query: String, _ offset: UInt64, _ limit: Int
    ) async throws -> ResourcePage<Participant>

    enum Failure: Equatable {
        case initial
        case nextPage
    }

    enum QueryState: Equatable {
        case empty
        case valid
        case tooLong
    }

    static let pageSize = 20
    static let maximumResults = 100
    static let maximumQueryBytes = BoundedMemberSearchInput.maximumBytes

    private(set) var query = ""
    private(set) var queryState: QueryState = .empty
    private(set) var members: [Participant] = []
    private(set) var nextOffset: UInt64?
    private(set) var isDebouncing = false
    private(set) var isLoading = false
    private(set) var isLoadingNextPage = false
    private(set) var failure: Failure?
    private var generation: UInt = 0

    func begin(query rawQuery: String) {
        begin(input: BoundedMemberSearchInput(rawQuery))
    }

    func begin(input: BoundedMemberSearchInput) {
        generation &+= 1
        query = input.text
        queryState = if input.isTooLong || query.utf8.count > Self.maximumQueryBytes {
            .tooLong
        } else if query.isEmpty {
            .empty
        } else {
            .valid
        }
        members = []
        nextOffset = nil
        isDebouncing = queryState == .valid
        isLoading = false
        isLoadingNextPage = false
        failure = nil
    }

    func reset() {
        begin(query: "")
    }

    func loadFirstPage(using loader: Loader) async {
        guard queryState == .valid, !isLoading, !isLoadingNextPage else { return }
        let requestQuery = query
        let requestGeneration = generation
        isDebouncing = false
        isLoading = true
        failure = nil
        defer {
            if matches(requestGeneration, query: requestQuery) {
                isLoading = false
            }
        }
        do {
            let page = try await loader(requestQuery, 0, Self.pageSize)
            guard matches(requestGeneration, query: requestQuery),
                  !Task.isCancelled
            else { return }
            guard page.items.count <= Self.pageSize,
                  Self.isValid(page.nextOffset, after: 0)
            else {
                failure = .initial
                return
            }
            members = Array(Self.uniqued(page.items).prefix(Self.maximumResults))
            nextOffset = members.count >= Self.maximumResults
                ? nil : page.nextOffset
        } catch {
            guard matches(requestGeneration, query: requestQuery),
                  !Task.isCancelled
            else { return }
            failure = .initial
        }
    }

    func loadNextPage(using loader: Loader) async {
        guard queryState == .valid, !isDebouncing,
              !isLoading, !isLoadingNextPage,
              let requestedOffset = nextOffset
        else { return }
        let requestQuery = query
        let requestGeneration = generation
        isLoadingNextPage = true
        failure = nil
        defer {
            if matches(requestGeneration, query: requestQuery) {
                isLoadingNextPage = false
            }
        }
        do {
            let page = try await loader(
                requestQuery, requestedOffset, Self.pageSize
            )
            guard matches(requestGeneration, query: requestQuery),
                  !Task.isCancelled
            else { return }
            guard page.items.count <= Self.pageSize,
                  Self.isValid(page.nextOffset, after: requestedOffset)
            else {
                failure = .nextPage
                return
            }
            members = Array(
                Self.uniqued(page.items, after: members)
                    .prefix(Self.maximumResults)
            )
            nextOffset = members.count >= Self.maximumResults
                ? nil : page.nextOffset
        } catch {
            guard matches(requestGeneration, query: requestQuery),
                  !Task.isCancelled
            else { return }
            failure = .nextPage
        }
    }

    private func matches(_ requestGeneration: UInt, query requestQuery: String) -> Bool {
        generation == requestGeneration && query == requestQuery
    }

    private static func isValid(
        _ candidate: UInt64?, after requestedOffset: UInt64
    ) -> Bool {
        guard let candidate else { return true }
        return candidate > requestedOffset
    }

    private static func uniqued(
        _ candidates: [Participant], after existing: [Participant] = []
    ) -> [Participant] {
        var result = existing
        var known = Set(existing.map(\.id))
        for candidate in candidates {
            guard known.insert(candidate.id).inserted else { continue }
            result.append(candidate)
        }
        return result
    }
}

enum MemberSearchPresentation: Equatable {
    case authenticationRequired
    case prompt
    case queryTooLong
    case loading
    case initialFailure
    case empty
    case results
}

@MainActor
func memberSearchPresentation(
    authenticated: Bool,
    search: MemberSearchState
) -> MemberSearchPresentation {
    if !authenticated { return .authenticationRequired }
    switch search.queryState {
    case .empty: return .prompt
    case .tooLong: return .queryTooLong
    case .valid: break
    }
    if search.isDebouncing ||
        (search.isLoading && search.members.isEmpty) {
        return .loading
    }
    if search.failure == .initial { return .initialFailure }
    return search.members.isEmpty ? .empty : .results
}

let maximumNewMessageParticipantSelections = 31

func canSelectNewMessageParticipant(selectedCount: Int) -> Bool {
    selectedCount < maximumNewMessageParticipantSelections
}

struct NewChatCreationIdentity: Equatable {
    private enum Target: Equatable {
        case members([String], String?)
        case contact(PersonalContactTarget, MemberIdentity?)
    }
    private(set) var value = StableIdentity.uuid()
    private(set) var createdAt = Date()
    private var target: Target?

    // An uncertain request keeps its exact key. Editing its recipients/name
    // starts another intent; it cannot overwrite or retarget the old outbox entry.
    @discardableResult
    mutating func prepare(participantIDs: [String], title: String?, directAddress: PersonalContactTarget? = nil,
                          directPeer: MemberIdentity? = nil) -> Bool {
        let next = directAddress.map { Target.contact($0, directPeer) } ?? .members(Array(Set(participantIDs)).sorted(),
            title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
        let changed = target != next
        if let target, target != next { self = Self() }
        target = next
        return changed
    }

    mutating func rotateAfterSuccess() {
        value = StableIdentity.uuid()
        createdAt = Date()
        target = nil
    }
}

struct NewMessageSearchIdentity: Hashable {
    let communityOrigin: String?
    let accountID: String?
    let memberID: String?
    let sessionAuthorizationContextID: UUID
}

private struct NewMessageSearchContext: Hashable {
    let input: BoundedMemberSearchInput
    let identity: NewMessageSearchIdentity
}

private struct NewMessageChatLookup: Equatable {
    let identity: NewMessageSearchIdentity
    let recipientID: String
}

private struct NewMessageExactLookup: Equatable {
    let identity: NewMessageSearchIdentity
    let scope: PersonalPresentation.Scope
    let contact: PersonalContactTarget
    let retry: Int
}
private enum NewMessageExactResult: Equatable {
    case found(DirectChatDiscovery)
    case unavailable, blocked, ambiguous, failed

    init(error: Error) {
        guard let error = error as? BasstokAPIError, !error.retryable else { self = .failed; return }
        switch error.status {
        case 404: self = .unavailable
        case 403: self = .blocked
        case 409 where error.code == "communication_conflict": self = .ambiguous
        default: self = .failed
        }
    }
}

// Removal, rather than appearance, ends this sheet's preparation lifetime.
// Native child controllers may cover it without dismantling its root view.
struct MessageCreationPresentationRemoval: UIViewRepresentable {
    let removed: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(removed: removed) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView(); view.isUserInteractionEnabled = false; return view
    }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.removed = removed }
    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.close() }
    @MainActor final class Coordinator {
        var removed: (() -> Void)?
        init(removed: @escaping () -> Void) { self.removed = removed }
        func close() { let action = removed; removed = nil; action?() }
    }
}

// Synchronous native removal closes admission without a SwiftUI State setter.
// UI clearing remains in the explicit close action; dismantle only releases work.
@MainActor private final class MessageCreationLifetime {
    var closed = false
}


struct NewMessageView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    private enum AuthoringField { case recipient, message }
    @State private var focusedField: AuthoringField?
    @State private var recipients = NewMessageRecipientEntry()
    @State private var contactSaving = PrivateContactPickerPresentation()
    @State private var search = MemberSearchState()
    @State private var title = ""
    @State private var creating = false
    @State private var creationIdentity = NewChatCreationIdentity()
    @State private var text = ""
    @State private var attachment: UploadAttachment?
    @State private var resolvedChat: Chat?
    @State private var submission: Submission?
    @State private var workspaceIdentity: NewMessageSearchIdentity?
    @State private var lifetime = MessageCreationLifetime()
    @State private var messageAdmitted = false
    @State private var photoEditing = MediaLibraryEditing()
    @State private var capture: AttachmentCapture?
    @State private var captureDraft: (recipients: NewMessageRecipientEntry, text: String)?
    @State private var showsFileImporter = false
    @State private var preparationTask: Task<Void, Never>?
    @State private var emailRecipient = ""
    @State private var showsEmail = false
    @State private var exactRead: (lookup: NewMessageExactLookup, result: NewMessageExactResult)?
    @State private var exactRetry = 0
    @State private var privateDestination: PrivateMessagesDestination?
    @State private var privateAttachmentWarning = false
    @State private var groupDestination: PrivateMessagesGroupDestination?
    @State private var groupIssue: String?
    @State private var roomsAvailable = false
    @State private var creationTask: Task<Void, Never>?
    @State private var manualSearchTask: Task<Void, Never>?
    @State private var contacts: [AccountContact] = []
    @State private var directoryContacts = RecipientSearch()
    @State private var recipientVisible = false
    @State private var contactsRevision = 0
    @State private var contactsFailed = false
    @State private var choosingContact: AccountContact?
    @State private var seededRecipient = false
    var initialRecipient = ""
    let didCreate: (Chat) -> Void
    var didCreateGroup: ((PrivateMessagesGroupDestination, String) -> Void)? = nil

    private struct Submission {
        let id = StableIdentity.uuid()
        let createdAt = Date()
        let body: String
        let attachment: UploadAttachment?
    }

    private func focusBinding(_ field: AuthoringField) -> Binding<Bool> {
        Binding(get: { focusedField == field }, set: { focused in
            if focused { focusedField = field }
            else if focusedField == field { focusedField = nil }
        })
    }
    private var editingRecipient: Bool {
        get { focusedField == .recipient }
        nonmutating set { focusBinding(.recipient).wrappedValue = newValue }
    }
    private var inputFocused: Bool {
        get { focusedField == .message }
        nonmutating set { focusBinding(.message).wrappedValue = newValue }
    }

    private var currentWorkspace: Bool {
        !closed && state.isAuthenticated && !state.phoneVerificationRequired && !state.accountPresentationUnavailable &&
            workspaceIdentity == searchIdentity
    }

    private var closed: Bool {
        get { lifetime.closed }
        nonmutating set { lifetime.closed = newValue }
    }

    private var preparingAttachment: Bool { preparationTask != nil || photoEditing.operation != nil }

    private var canSubmit: Bool {
        if isHostedGroup {
            return currentWorkspace && !creating && recipients.input.text.isEmpty &&
                PrivateMessagingRoom.validTitle(hostedGroupTitle) && attachment == nil
        }
        return currentWorkspace && !creating &&
            (ownPhoneRecipient != nil || exactDiscovery != nil || recipients.canContinue) &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil)
    }

    private var canSend: Bool { canSubmit && !preparingAttachment }

    private var isHostedGroup: Bool { recipients.hosted.count > 1 }
    private var hostedGroupTitle: String {
        let entered = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !entered.isEmpty { return entered }
        let names = recipients.hosted.map(\.displayName).joined(separator: ", ")
        return PrivateMessagingRoom.validTitle(names) ? names : localized("Encrypted group")
    }
    private var allowsLocalRecipients: Bool { recipients.hosted.isEmpty }

    private var captureSelection: Binding<AttachmentCapture?> {
        Binding(get: { capture }, set: { kind in
            captureDraft = kind == nil ? nil : (recipients, text)
            capture = kind
        })
    }

    private var selected: [String] { recipients.participantIDs }

    private var searchInput: BoundedMemberSearchInput {
        get { recipients.input }
        nonmutating set { recipients.input = newValue }
    }

    private var matchingContacts: [AccountContact] {
        guard state.isAuthenticated, !searchInput.text.isEmpty else { return [] }
        return Array(contacts.lazy.filter { $0.matches(searchInput.text) }.prefix(50))
    }

    private var directoryContactContext: RecipientSearch.Context {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: searchInput.text, contactsRevision: state.privateContacts.revision,
            emailRevision: state.personalPresentation.mailbox.emailRevision, mailboxRevision: state.personalPresentation.mailbox.mailboxAccessRevision, kind: .message)
    }
    private struct DirectoryContactRead: Equatable {
        let context: RecipientSearch.Context
        let active: Bool
    }
    private var directoryContactRead: DirectoryContactRead {
        .init(context: directoryContactContext, active: recipientVisible && scenePhase == .active &&
            !creating && selected.isEmpty && state.privateContacts.canRead &&
            !directoryContactContext.query.isEmpty && contactAddress == nil && ownPhoneRecipient == nil)
    }

    private var matchingDirectoryContacts: [ContactDirectoryEntry] {
        guard directoryContactRead.active, directoryContacts.context == directoryContactContext else { return [] }
        return directoryContacts.entries.filter { entry in
            guard let value = entry.target.recipient else { return false }
            return !matchingContacts.contains { $0.recipients.contains(value) }
        }
    }

    private var ownPhoneRecipient: Participant? {
        guard recipients.tokens.isEmpty, !searchInput.isTooLong, state.isOwnVerifiedPhone(searchInput.text) else { return nil }
        return state.ownMessageRecipient
    }

    private var contactAddress: PersonalContactTarget? {
        selected.isEmpty && !searchInput.isTooLong && ownPhoneRecipient == nil ? PersonalContactTarget(searchInput.text) : nil
    }

    private var emailAddress: String? {
        recipients.tokens.isEmpty && contactAddress == nil ? newMessageEmailAddress(searchInput.text) : nil
    }

    private var phoneInput: Bool { selected.isEmpty && ownPhoneRecipient == nil && pickedPhoneNumber(searchInput.text) != nil }

    private var searchContext: NewMessageSearchContext {
        NewMessageSearchContext(
            input: searchInput,
            identity: searchIdentity
        )
    }

    private var existingChatLookup: NewMessageChatLookup? {
        guard currentWorkspace, !creating else { return nil }
        guard let recipientID = ownPhoneRecipient?.id ?? (selected.count == 1 && searchInput.text.isEmpty ? selected.first : nil) else { return nil }
        return .init(identity: searchIdentity, recipientID: recipientID)
    }

    private var exactLookup: NewMessageExactLookup? {
        guard currentWorkspace, let contactAddress else { return nil }
        return .init(identity: searchIdentity, scope: state.personalPresentationScope, contact: contactAddress, retry: exactRetry)
    }

    private var exactResult: NewMessageExactResult? {
        guard let exactRead, exactRead.lookup == exactLookup else { return nil }
        return exactRead.result
    }

    private var exactDiscovery: DirectChatDiscovery? {
        if case let .found(discovery) = exactResult { return discovery }
        return nil
    }

    private var recipientEntry: Binding<NewMessageRecipientEntry> {
        let identity = searchIdentity
        return Binding(get: { recipients }, set: {
            guard identity == searchIdentity, !creating else { return }
            recipients = $0
        })
    }

    private var searchIdentity: NewMessageSearchIdentity {
        NewMessageSearchIdentity(
            communityOrigin: state.connection?.baseURL.absoluteString,
            accountID: state.connection?.accountID,
            memberID: state.member?.id,
            sessionAuthorizationContextID: state.sessionAuthorizationContextID
        )
    }

    private func recipientList(exact renderedExactLookup: NewMessageExactLookup?) -> some View {
        let renderedDirectory = directoryContactRead
        return List {
            Section {
                HStack(alignment: .center, spacing: 8) {
                    Text(localized("To") + ":")
                        .foregroundStyle(.secondary)
                    RecipientField(entry: recipientEntry, isEditing: focusBinding(.recipient),
                        accessibilityLabel: localized("Phone number or Basstok email"))
                        .id(searchIdentity)
                    RecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
                        enabled: !creating, iconOnly: true, kind: .phoneOrEmail, iconName: "plus.circle",
                        identifier: "new-message-contacts", prepare: { editingRecipient = false }) { input in
                            if let input, let value = pickedPhoneNumber(input) ?? newMessageEmailAddress(input) {
                                chooseContactRecipient(value)
                            }
                        }
                        .frame(width: 44, height: 44)
                }
                PrivateContactPickerStatus(model: contactSaving)
                if recipients.tokens.isEmpty, searchInput.text.isEmpty, editingRecipient {
                    Button(localized("Message yourself"), systemImage: "person.crop.circle") {
                        editingRecipient = false
                        if let recipient = state.ownMessageRecipient {
                            recipients.select(recipient)
                        }
                    }
                        .disabled(creating || !state.isAuthenticated)
                        .accessibilityIdentifier("message-yourself")
                }
                if recipients.tokens.count == maximumNewMessageParticipantSelections {
                    Text(localized("You can message up to 31 other people at once."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if selected.count > 1 || isHostedGroup {
                Section {
                    TextField(localized("Chat name (optional)"), text: $title)
                        .accessibilityIdentifier("group-title")
                } footer: {
                    Text(localized(isHostedGroup ? "Messages can be sent when the invited members have joined." :
                        "Private chat with the people you choose."))
                        .accessibilityIdentifier("new-message-private-chat")
                }
            }

            if contactAddress == nil, ownPhoneRecipient == nil, selected.isEmpty {
                if !matchingContacts.isEmpty || !matchingDirectoryContacts.isEmpty {
                    Section(localized("Contacts")) {
                        ForEach(matchingContacts) { contact in
                            Button {
                                if contact.recipients.count == 1 { chooseContactRecipient(contact.recipients[0]) }
                                else { editingRecipient = false; choosingContact = contact }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(contact.name).foregroundStyle(.primary)
                                    if contact.recipients.count == 1 {
                                        Text(verbatim: contact.recipients[0]).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .accessibilityIdentifier("new-message-device-contact")
                        }
                        ForEach(matchingDirectoryContacts) { contact in
                            Button {
                                guard renderedDirectory == directoryContactRead, renderedDirectory.active,
                                      directoryContacts.context == renderedDirectory.context, directoryContacts.entries.contains(contact),
                                      let value = contact.target.recipient else { return }
                                chooseContactRecipient(value)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: contact.displayName).foregroundStyle(.primary)
                                    if let value = contact.target.value { Text(verbatim: value).font(.subheadline).foregroundStyle(.secondary) }
                                }
                            }
                            .accessibilityIdentifier("new-message-directory-" + contact.target.key)
                        }
                    }
                }
                if contactsFailed {
                    Button(localized("Reload contacts")) { contactsRevision &+= 1 }
                }
                if directoryContacts.nextCursor != nil {
                    Button("More contacts") { Task { await loadDirectoryContacts(more: true) } }
                        .disabled(directoryContacts.busy)
                }
                if directoryContacts.failed {
                    Text("Contacts unavailable").font(.footnote).foregroundStyle(.secondary)
                    Button("Try again") { Task { await loadDirectoryContacts() } }
                }
            }

            if let ownPhoneRecipient {
                Section {
                    SwiftUI.Label(ownPhoneRecipient.displayName, systemImage: "person.crop.circle")
                        .accessibilityIdentifier("new-message-own-phone")
                }
            } else if let contactAddress {
                Section {
                    switch exactResult {
                    case let .found(discovery):
                        Button {
                            guard let renderedExactLookup, renderedExactLookup == exactLookup,
                                  exactDiscovery == discovery else { return }
                            if roomsAvailable {
                                recipients.selectHosted(.init(contact: renderedExactLookup.contact,
                                    member: discovery.recipient.member, displayName: discovery.recipient.displayName))
                                editingRecipient = true
                            } else {
                                _ = openPrivateRecipient(renderedExactLookup, discovery: discovery)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                // This is a foreign qualified recipient. Never look up
                                // a local avatar using just their Member id.
                                MemberAvatar(name: discovery.recipient.displayName, size: 34)
                                Text(verbatim: discovery.recipient.displayName).foregroundStyle(.primary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(recipients.hosted.count == maximumNewMessageParticipantSelections &&
                            !recipients.hosted.contains(where: { $0.member == discovery.recipient.member }))
                        .accessibilityIdentifier("new-message-exact-recipient")
                    case .unavailable:
                        exactUnavailable("No Basstok account found for this recipient.", contact: contactAddress)
                    case .blocked:
                        exactUnavailable("This recipient is unavailable.", contact: contactAddress)
                    case .ambiguous:
                        exactUnavailable("This recipient matches more than one Basstok account.", contact: contactAddress)
                    case .failed:
                        Text(localized("Couldn’t open this contact")).foregroundStyle(.secondary)
                        Button(localized("Try Again")) { exactRetry &+= 1 }
                            .accessibilityIdentifier("new-message-contact-retry")
                    case nil:
                        ProgressView().accessibilityLabel(localized("Searching…"))
                            .accessibilityIdentifier("new-message-contact-loading")
                    }
                }
            }
            if recipients.hasExternalInput, !selected.isEmpty, contactAddress == nil, ownPhoneRecipient == nil {
                Section {
                    Text(localized("Use a separate message for phone numbers or email addresses."))
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("new-message-separate-recipient")
                }
            } else if phoneInput, contactAddress == nil {
                Section {
                    Text(localized("Enter a number with its country code."))
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("new-message-phone-country")
                }
            } else if let address = emailAddress {
                Section {
                    Button(localized("Email"), systemImage: "envelope") { createEmail(address) }
                        .accessibilityIdentifier("new-message-email")
                    Text(verbatim: address).foregroundStyle(.secondary)
                }
            } else if contactAddress == nil, ownPhoneRecipient == nil, allowsLocalRecipients {
                searchResults
            }
        }
        .listStyle(.plain)
        .disabled(creating)
        .scrollDismissesKeyboard(.interactively)
    }

    var body: some View {
        let renderedExactLookup = exactLookup
        NavigationStack {
            VStack(spacing: 0) {
                recipientList(exact: renderedExactLookup)
                authoringControls
                    .layoutPriority(inputFocused && attachment != nil ? 1 : 0)
            }
            .navigationTitle(localized("New Message"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $privateDestination) { destination in
                PrivateMessagesDetail(destination: destination, text: $text)
            }
            .navigationDestination(item: $groupDestination) { destination in
                PrivateMessagesGroupDetail(destination: destination, text: $text)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Cancel"), systemImage: "xmark") { closeWorkspace() }
                        .labelStyle(.iconOnly)
                }
            }
            .task(id: searchContext) {
                manualSearchTask?.cancel()
                manualSearchTask = nil
                search.begin(input: searchInput)
                guard search.queryState == .valid, state.isAuthenticated,
                      contactAddress == nil,
                      newMessageEmailAddress(searchInput.text) == nil,
                      pickedPhoneNumber(searchInput.text) == nil else { return }
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await loadFirstPage()
            }
            .task(id: existingChatLookup) { await openExistingChat() }
            .task(id: renderedExactLookup) { await readExactContact(renderedExactLookup) }
            .task(id: searchIdentity) {
                let identity = searchIdentity
                guard !state.isCommunityContext, state.selectedTab == .messages else { return }
                let available = (try? await state.supportsPrivateMessagingRooms()) == true
                guard identity == searchIdentity, !Task.isCancelled else { return }
                roomsAvailable = available
            }
            .task(id: contactsRevision) { await loadContacts() }
            .task(id: directoryContactRead) {
                directoryContacts.clear()
                guard directoryContactRead.active else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                await loadDirectoryContacts()
            }
            .onAppear {
                recipientVisible = true
                if !seededRecipient {
                    seededRecipient = true
                    workspaceIdentity = searchIdentity
                    if let address = BasstokContactAddress(initialRecipient) { searchInput = BoundedMemberSearchInput(address.address) }
                    if selected.isEmpty { editingRecipient = true }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)
                .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in
                contacts = []
                choosingContact = nil
                contactsRevision &+= 1
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { contactsRevision &+= 1 }
            }
            .confirmationDialog(choosingContact?.name ?? "", isPresented: Binding(
                get: { choosingContact != nil }, set: { if !$0 { choosingContact = nil } }
            ), titleVisibility: .visible) {
                if let contact = choosingContact {
                    ForEach(contact.recipients, id: \.self) { number in
                        Button(PhoneCall.displayNumber(number)) { chooseContactRecipient(number) }
                            .accessibilityIdentifier("new-message-device-number")
                    }
                }
            }
            .onChange(of: searchIdentity) {
                closeWorkspace()
                contacts = []
                choosingContact = nil
                contactsRevision &+= 1
                manualSearchTask?.cancel()
                manualSearchTask = nil
                search.reset()
                recipients.reset()
                editingRecipient = false
                title = ""
                if !messageAdmitted { creationTask?.cancel() }
                emailRecipient = ""
                showsEmail = false
                creating = false
                creationIdentity = NewChatCreationIdentity()
                exactRead = nil
                groupDestination = nil
                groupIssue = nil
                roomsAvailable = false
            }
            .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
                if unavailable { closeWorkspace() }
            }
            .alert(localized("Only text is available in private messages."), isPresented: $privateAttachmentWarning) {
                Button(localized("OK"), role: .cancel) {}
            } message: {
                Text(localized("Remove the attachment to continue."))
            }
            .onChange(of: selected) {
                if !selected.isEmpty, !creating { editingRecipient = false; inputFocused = true }
            }
            .onChange(of: recipients.tokens) { groupIssue = nil }
            .onDisappear {
                recipientVisible = false; directoryContacts.clear()
                contacts = []
                choosingContact = nil
                manualSearchTask?.cancel()
                manualSearchTask = nil
                search.reset()
                if !messageAdmitted { creationTask?.cancel() }
            }
            .sheet(isPresented: $showsEmail, onDismiss: { emailRecipient = "" }) {
                MailboxComposeEntry(recipient: emailRecipient)
            }
        }
        .interactiveDismissDisabled(creating || preparingAttachment || photoEditing.presented ||
            photoEditing.request != nil || capture != nil || attachment != nil || !text.isEmpty)
        .sheet(item: $capture) { kind in
            let draft = captureDraft
            AttachmentCaptureSheet(kind: kind, scope: .messageCreation, startsWithPhoto: true) { value in
                if kind != .audio, let draft {
                    receiveMediaSelection(value, recipients: draft.recipients, body: draft.text)
                } else { receiveAttachment(value) }
            }
        }
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first, currentWorkspace else { return }
            if chooseMedia(file: url) { return }
            importAttachment(url)
        }
        .noticeAlert(state, active: currentWorkspace)
        .modifier(AttachmentMediaEditor(editor: photoEditing, scope: .messageCreation) { replacement, original in
            if let original {
                guard case .attachment(let expected) = original, attachment == expected else {
                    Task { await state.discardStagedAttachment(replacement, scope: .messageCreation) }; return
                }
            }
            receiveAttachment(replacement)
        })
        .modifier(MediaEditingWorkspace())
        .background(MessageCreationPresentationRemoval(removed: retireWorkspace)
            .frame(width: 0, height: 0).accessibilityHidden(true))
        .onDisappear {
            if !currentWorkspace { closeWorkspace(dismiss: false) }
        }
    }

    private func exactUnavailable(_ message: String, contact: PersonalContactTarget) -> some View {
        let identifier: String
        if case .phone = contact { identifier = "new-message-phone-unavailable" }
        else { identifier = "new-message-contact-unavailable" }
        return Text(localized(message)).foregroundStyle(.secondary).accessibilityIdentifier(identifier)
    }

    private var authoringControls: some View {
        VStack(spacing: 4) {
            if let groupIssue {
                Text(verbatim: groupIssue).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("new-message-group-error")
            }
            if let attachment {
                HStack(alignment: .top) {
                    AttachmentDraftPreview(attachment: attachment, editingText: focusedField != nil) {
                        guard currentWorkspace, !creating, !preparingAttachment,
                              self.attachment == attachment else { return }
                        photoEditing.edit(attachment, state: state) {
                            currentWorkspace && !creating && self.attachment == attachment
                        }
                    }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("attachment-draft-preview")
                    Button(localized("Remove attachment"), systemImage: "xmark.circle.fill") { removeAttachment() }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        .accessibilityIdentifier("new-message-remove-attachment")
                }
                .padding(.horizontal, 16)
                .disabled(creating)
            }
            HStack(spacing: 8) {
                Menu {
                    Button(localized("Photos"), systemImage: "photo") { _ = chooseMedia() }
                    CameraMovieButton(capture: captureSelection)
                    Button(localized("Audio"), systemImage: "waveform") { captureSelection.wrappedValue = .audio }
                    Button(localized("Files"), systemImage: "folder") { showsFileImporter = true }
                } label: {
                    SwiftUI.Label(localized("Add attachment"), systemImage: "plus")
                        .labelStyle(.iconOnly).font(.system(size: 22)).frame(width: 44, height: 44)
                }
                .accessibilityIdentifier("message-add-attachment")
                .disabled(!currentWorkspace || !recipients.hosted.isEmpty)
                ChatTextInput(text: $text, focused: focusBinding(.message), editingContext: nil,
                    editable: currentWorkspace && !creating, send: { isHostedGroup ? false : create() })
                    .id(searchIdentity)
                    .padding(.horizontal, 12)
                if isHostedGroup {
                    Button(localized("Create encrypted group")) { _ = create() }
                        .accessibilityIdentifier("new-encrypted-group")
                        .disabled(!canSend)
                } else {
                    Button { _ = create() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(localized("Send message"))
                    .accessibilityIdentifier("send-message")
                    .disabled(!canSend)
                }
            }
            .padding(6)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func receiveAttachment(_ value: UploadAttachment) {
        guard currentWorkspace, !creating else {
            Task { await state.discardStagedAttachment(value, scope: .messageCreation) }; return
        }
        removeAttachment()
        attachment = value
    }


    private func receiveMediaSelection(_ value: UploadAttachment, recipients selectedRecipients: NewMessageRecipientEntry,
        body: String) {
        guard currentWorkspace, !creating, scenePhase == .active,
              recipients == selectedRecipients, text == body else {
            Task { await state.discardStagedAttachment(value, scope: .messageCreation) }
            return
        }
        receiveAttachment(value)
        // Selection is Send only after the destination was addressed. A
        // recipientless selection retains the ordinary unsent preview/editor.
        if ownPhoneRecipient != nil || exactDiscovery != nil || recipients.canContinue {
            _ = create(mediaSelection: true)
        }
    }

    private func chooseMedia(file: URL? = nil) -> Bool {
        guard currentWorkspace, !creating, !preparingAttachment else { return false }
        let selectedRecipients = recipients, body = text
        let isCurrent: @MainActor () -> Bool = {
            currentWorkspace && !creating && scenePhase == .active && recipients == selectedRecipients && text == body
        }
        let receive: @MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void = { media, fence in
            guard isCurrent(),
                  let value = await editedMediaAttachment(media, state: state, scope: .messageCreation, fence: fence) else { return }
            receiveMediaSelection(value, recipients: selectedRecipients, body: body)
        }
        if let file { return photoEditing.selectFile(file, state: state, isCurrent: isCurrent, receive: receive) }
        photoEditing.choose(state: state, isCurrent: isCurrent, receive: receive)
        return true
    }

    private func removeAttachment() {
        guard !creating else { return }
        let removed = attachment
        attachment = nil
        submission = nil
        if let removed { Task { await state.discardStagedAttachment(removed, scope: .messageCreation) } }
    }

    private func importAttachment(_ url: URL) {
        guard currentWorkspace, !creating, preparationTask == nil else { return }
        let fence = state.presentationPublicationFence()
        preparationTask = Task {
            defer { preparationTask = nil }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let prepared = await state.prepareFileAttachment(url, scope: .messageCreation) else { return }
            guard !Task.isCancelled, currentWorkspace,
                  state.canStageAttachment(in: .messageCreation, admittedUnder: fence) else {
                await state.discardStagedAttachment(prepared, scope: .messageCreation); return
            }
            receiveAttachment(prepared)
        }
    }

    private func closeWorkspace(dismiss shouldDismiss: Bool = true) {
        guard !closed else { return }
        retireWorkspace()
        inputFocused = false
        attachment = nil; text = ""; submission = nil; resolvedChat = nil; exactRead = nil; privateDestination = nil
        groupDestination = nil; groupIssue = nil
        if shouldDismiss { dismiss() }
    }

    private func retireWorkspace() {
        guard !closed else { return }
        closed = true
        photoEditing.cancel()
        let send = creationTask, preparation = preparationTask
        if !messageAdmitted { send?.cancel() }
        preparation?.cancel()
        let owned = attachment.map { [$0] } ?? []
        Task {
            await send?.value
            await preparation?.value
            await state.discardStagedAttachments(owned, scope: .messageCreation)
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        switch memberSearchPresentation(
            authenticated: state.isAuthenticated,
            search: search
        ) {
        case .authenticationRequired:
            ContentUnavailableView {
                SwiftUI.Label(localized("Recover account"), systemImage: "person.crop.circle.badge.xmark")
            } description: {
                Text(localized("Recover your account to find people."))
            }
        case .prompt:
            EmptyView()
        case .queryTooLong:
            ContentUnavailableView {
                SwiftUI.Label(localized("Search is too long"), systemImage: "text.badge.xmark")
            } description: {
                Text(localized("Use a shorter name to search this community."))
            }
        case .loading:
            // Typing is optional background lookup. A deliberate retry still
            // shows progress; the existing presenter keeps pending reads out
            // of the completed-empty state.
            if manualSearchTask != nil { ProgressView(localized("Searching…")) }
        case .initialFailure:
            if matchingContacts.isEmpty {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Couldn’t search"), systemImage: "exclamationmark.magnifyingglass")
                } description: {
                    Text(localized("Check your connection and try again."))
                } actions: {
                    Button(localized("Try Again"), action: retryFirstPage)
                }
            } else {
                Button(localized("Search Basstok again"), action: retryFirstPage)
            }
        case .empty:
            if matchingContacts.isEmpty {
                ContentUnavailableView {
                    SwiftUI.Label(localized("No people found"), systemImage: "person.slash")
                } description: {
                    Text(localized("No matching people were found."))
                } actions: {
                    memberSearchPaging
                }
            } else { memberSearchPaging }
        case .results:
            Section(localized("People")) {
                ForEach(search.members) { member in
                    let recipient = member.id == state.member?.id ? state.ownMessageRecipient ?? member : member
                    let cannotSelect = !selected.contains(member.id) &&
                        !canSelectNewMessageParticipant(selectedCount: selected.count)
                    Button {
                        recipients.select(recipient)
                        editingRecipient = true
                    } label: {
                        HStack(spacing: 10) {
                            MemberAvatar(name: recipient.displayName, memberID: member.id, size: 34)
                            Text(recipient.displayName)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: selected.contains(member.id)
                                ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(
                                    selected.contains(member.id)
                                        ? Color.accentColor : Color.secondary
                                )
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(cannotSelect)
                    .accessibilityValue(selected.contains(member.id) ? localized("Selected") : localized("Not selected"))
                    .accessibilityHint(cannotSelect
                        ? localized("You can message up to 31 other people at once.")
                        : "")
                    .accessibilityIdentifier("message-member-\(member.id)")
                }

                memberSearchPaging
            }
        }
    }

    @ViewBuilder private var memberSearchPaging: some View {
        if search.isLoadingNextPage {
            ProgressView(localized("Searching more…"))
        } else if search.failure == .nextPage {
            Button(localized("Try Loading More"), action: requestNextPage)
        } else if search.nextOffset != nil {
            Button(localized("More results"), action: requestNextPage)
        }
    }

    private func loadDirectoryContacts(more: Bool = false) async {
        let requested = directoryContactRead
        guard requested.active else { return }
        await directoryContacts.load(requested.context, more: more, stillCurrent: {
            requested == directoryContactRead
        }, read: { query, cursor, limit in try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit) })
    }

    private func loadContacts() async {
        let identity = searchIdentity
        contacts = []
        choosingContact = nil
        contactsFailed = false
        let access = CNContactStore.authorizationStatus(for: .contacts)
        guard state.isAuthenticated else { return }
        do {
            let result = try await state.privateContacts.loadContacts()
            try Task.checkCancellation()
            guard identity == searchIdentity, access == CNContactStore.authorizationStatus(for: .contacts) else { return }
            contacts = result.contacts
            contactsFailed = result.syncFailed
        } catch {
            guard !Task.isCancelled, identity == searchIdentity else { return }
            contactsFailed = true
        }
    }

    private func chooseContactRecipient(_ value: String) {
        choosingContact = nil
        searchInput = BoundedMemberSearchInput(value)
        editingRecipient = true
    }

    private func openExistingChat() async {
        guard let lookup = existingChatLookup else { return }
        do {
            let chat = try await state.existingChat(recipientID: lookup.recipientID)
            guard !Task.isCancelled, currentWorkspace, lookup == existingChatLookup, let chat else { return }
            // Keep meaningful unadmitted work in this same composer. An empty
            // recipient selection can enter the existing history immediately.
            guard hasNoUnsentWork else { return }
            openDiscoveredChat(chat)
        } catch {
            // Ordinary selection is still usable when optional lookup fails;
            // explicit Send retains creation's existing authorization/retry path.
        }
    }

    private var hasNoUnsentWork: Bool {
        text.isEmpty && attachment == nil && !preparingAttachment && capture == nil &&
            !photoEditing.presented && photoEditing.request == nil
    }

    private func openDiscoveredChat(_ chat: Chat) {
        guard currentWorkspace, !creating, hasNoUnsentWork, !state.isChatUnavailable(chat.id) else { return }
        focusedField = nil
        closed = true
        didCreate(chat)
    }

    private func readExactContact(_ requested: NewMessageExactLookup?) async {
        guard !Task.isCancelled, requested == exactLookup else { return }
        guard let lookup = requested else { exactRead = nil; return }
        guard exactRead?.lookup != lookup else { return }
        exactRead = nil
        do {
            // Like name search, coalesce typing into one exact lookup. This
            // never searches a number prefix or delays sending a resolved draft.
            if editingRecipient { try await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, lookup == exactLookup else { return }
            let discovery = try await state.discoverDirectChat(lookup.contact)
            guard !Task.isCancelled, lookup == exactLookup else { return }
            exactRead = (lookup, .found(discovery))
        } catch {
            guard !Task.isCancelled, lookup == exactLookup, !(error is CancellationError) else { return }
            exactRead = (lookup, .init(error: error))
        }
    }

    private func openPrivateRecipient(_ lookup: NewMessageExactLookup, discovery: DirectChatDiscovery) -> Bool {
        guard currentWorkspace, !creating, !preparingAttachment, privateDestination == nil,
              lookup == exactLookup, discovery == exactDiscovery else { return false }
        guard attachment == nil else { privateAttachmentWarning = true; return false }
        focusedField = nil
        privateDestination = .init(source: .contact(lookup.contact, discovery.recipient.member), title: discovery.recipient.displayName)
        return true
    }

    private func loadFirstPage() async {
        await search.loadFirstPage { query, offset, limit in
            try await state.searchMembers(query, offset: offset, limit: limit)
        }
    }

    private func retryFirstPage() {
        manualSearchTask?.cancel()
        manualSearchTask = Task { await loadFirstPage() }
    }

    private func loadNextPage() async {
        await search.loadNextPage { query, offset, limit in
            try await state.searchMembers(query, offset: offset, limit: limit)
        }
    }

    private func requestNextPage() {
        manualSearchTask?.cancel()
        manualSearchTask = Task { await loadNextPage() }
    }

    @discardableResult
    private func create(mediaSelection: Bool = false) -> Bool {
        guard canSubmit, !preparingAttachment || mediaSelection,
              searchInput.text.isEmpty || contactAddress != nil || ownPhoneRecipient != nil else { return false }
        let fence = state.presentationPublicationFence()
        let identity = searchIdentity
        if isHostedGroup { return createEncryptedGroup() }
        if let person = recipients.hosted.first {
            guard attachment == nil else { privateAttachmentWarning = true; return false }
            focusedField = nil
            privateDestination = .init(source: .contact(person.contact, person.member), title: person.displayName)
            return true
        }
        if let lookup = exactLookup {
            guard let discovery = exactDiscovery else { return false }
            return openPrivateRecipient(lookup, discovery: discovery)
        }
        let participantIDs = ownPhoneRecipient.map { [$0.id] } ?? selected
        let requestedTitle = selected.count > 1 ? title : nil
        if creationIdentity.prepare(participantIDs: participantIDs, title: requestedTitle) {
            resolvedChat = nil
            submission = nil
        }
        let request = creationIdentity
        let message: Submission
        if let submission, submission.body == text, submission.attachment == attachment { message = submission }
        else { message = Submission(body: text, attachment: attachment); submission = message }
        creating = true
        creationTask = Task {
            defer { if identity == searchIdentity, !closed { creating = false } }
            guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
            if participantIDs.count > 1, !state.isCommunityContext, state.selectedTab == .messages {
                do {
                    if try await state.supportsPrivateMessagingRooms() {
                        guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
                        roomsAvailable = true
                        groupIssue = localized("Use each person’s exact phone number or Basstok email to build an encrypted group.")
                        return
                    }
                    roomsAvailable = false
                } catch {
                    guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
                    groupIssue = localized("Couldn’t load this encrypted group. Try again.")
                    return
                }
            }
            guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
            let created: Chat?
            if let resolvedChat { created = resolvedChat }
            else {
                created = await state.createChat(id: request.value, createdAt: request.createdAt,
                    participantIDs: participantIDs, title: requestedTitle)
            }
            guard let chat = created, identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
            resolvedChat = chat
            let admitted = await state.sendCapturedMessage(message.attachment, body: message.body,
                id: message.id, createdAt: message.createdAt, chatID: chat.id, admittedUnder: fence,
                onAdmitted: {
                    messageAdmitted = true
                    guard identity == searchIdentity, currentWorkspace, !Task.isCancelled,
                          !state.isChatUnavailable(chat.id) else { return }
                    closed = true
                    attachment = nil; text = ""; submission = nil
                    creationIdentity.rotateAfterSuccess()
                    didCreate(chat)
                })
            guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
            guard admitted else { return }
            guard !state.isChatUnavailable(chat.id) else { closeWorkspace(); return }
        }
        return true
    }

    private func createEncryptedGroup() -> Bool {
        guard isHostedGroup, groupDestination == nil, roomsAvailable,
              text.utf8.count <= ChatEditingBuffers.maximumTextBytes else { return false }
        let people = recipients.hosted
        let title = hostedGroupTitle
        let identity = searchIdentity
        groupIssue = nil
        creating = true
        creationTask = Task {
            defer { if identity == searchIdentity && !closed { creating = false } }
            do {
                let room = try await state.createPrivateMessagingRoom(
                    people.map { (contact: $0.contact, member: $0.member) }, title: title)
                guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
                focusedField = nil
                let destination = PrivateMessagesGroupDestination(room: room, names: Dictionary(uniqueKeysWithValues:
                    people.map { ($0.member, $0.displayName) }))
                if let didCreateGroup {
                    closed = true
                    didCreateGroup(destination, text)
                    text = ""
                } else {
                    groupDestination = destination
                }
            } catch {
                guard identity == searchIdentity, currentWorkspace, !Task.isCancelled else { return }
                groupIssue = localized("Couldn’t load this encrypted group. Try again.")
            }
        }
        return true
    }

    private func createEmail(_ address: String) {
        guard !creating, selected.isEmpty else { return }
        focusedField = nil
        emailRecipient = address
        showsEmail = true
    }


}


func smsStatusText(_ status: MessageSMS.Status) -> String {
    switch status {
    case .received: localized("Received")
    case .unconfirmed: localized("Sending status is not confirmed. Check your messages before sending again.")
    case .accepted: localized("Sent")
    case .sent: localized("Sent")
    case .delivered: localized("Delivered")
    case .failed: localized("Delivery failed")
    }
}

func smsReceiveText(_ status: String) -> String {
    switch status {
    case "not_connected": localized("No phone number connected.")
    case "needs_setup": localized("Receiving needs Telnyx webhook setup.")
    case "awaiting_test": localized("The webhook is configured. Send a test text to this number to confirm receiving.")
    case "ready": localized("Ready to receive texts.")
    default: localized("Text receiving is unavailable.")
    }
}

struct ChatCallingView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let chatID: ChatLocator
    let setupOnly: Bool
    @State private var calling: ChatCalling?
    @State private var busy = false
    @State private var failure: String?
    @State private var registrar = ""
    @State private var username = ""
    @State private var password = ""
    @State private var port = "5061"
    @State private var realm = ""
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var number = ""
    @State private var showsActivation = false
    @State private var showsConnection = false

    init(chatID: ChatLocator, number: String = "", setupOnly: Bool = false) {
        self.chatID = chatID
        self.setupOnly = setupOnly
        _number = State(initialValue: number)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if busy { ProgressView() }
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let calling {
                        if let connection = calling.connection { Text(verbatim: connection.address) }
                        Text(registrationText(calling.registration))
                    }
                    Button(localized("Refresh status")) { perform(.load) }.disabled(busy)
                    if !setupOnly {
                        NavigationLink(localized("Text using calling account")) {
                            CallingTextView(chatID: chatID, recipient: number)
                        }
                        NavigationLink(localized("Send fax")) { FaxSendView(chatID: chatID, recipient: number) }
                        Button(localized("Phone settings")) { showsConnection = true }
                            .accessibilityIdentifier("phone-call-settings")
                    }
                }
                if setupOnly, let calling, let connection = calling.connection {
                    Section(localized("Faxes")) {
                        Text(localized("Receive faxes as PDFs in this Chat. Your provider must support fax calls. Charges may apply."))
                        Text(localized("With fax receiving on, incoming calls to this connection are answered as faxes. Use a dedicated fax number and calling account."))
                            .foregroundStyle(.secondary)
                        Text(localized(connection.faxReceivingEnabled ? "Fax receiving is on." : "Fax receiving is off."))
                        if !calling.faxReceivingSupported {
                            Text(localized("Fax receiving is not available here yet."))
                        } else if connection.faxReceivingEnabled && calling.registration != .registered {
                            Text(localized("Faxes can arrive after your calling account reconnects."))
                        }
                        if calling.canManage {
                            Button(localized(connection.faxReceivingEnabled ? "Turn off fax receiving" : "Turn on fax receiving")) {
                                perform(.faxReceiving(connectionID: connection.connectionID, enabled: !connection.faxReceivingEnabled))
                            }.disabled(busy || (!connection.faxReceivingEnabled && !calling.faxReceivingSupported))
                        }
                    }
                }
                if setupOnly, let calling, !calling.canManage {
                    if state.isPendingFounder {
                        Section {
                            Button(localized("Enable phone setup")) {
                                state.activatesManager = true
                                showsActivation = true
                            }
                        }
                    } else if calling.connection == nil {
                        Section { Text(localized("An admin can connect a phone for this account.")) }
                    }
                }
                if setupOnly, calling?.canManage == true {
                    if calling?.connection != nil {
                        Section(localized("Calling account")) {
                            Button(localized("Reconnect")) { perform(.reconnect) }.disabled(busy)
                            Button(localized("Disconnect"), role: .destructive) { perform(.remove) }.disabled(busy)
                        }
                    } else {
                        Section(localized("Connect a calling account")) {
                            Text(localized("Connecting lets this Chat’s human participants send faxes and supported account texts. Your provider may charge for both."))
                            TextField(localized("Registrar"), text: $registrar)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            TextField(localized("Username"), text: $username)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            SecureField(localized("Password"), text: $password)
                            DisclosureGroup(localized("Advanced connection settings")) {
                                TextField(localized("TLS port"), text: $port).keyboardType(.numberPad)
                                TextField(localized("Authentication realm"), text: $realm)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                Text(localized("Leave the realm blank unless your provider gives you a different value."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button(localized("Connect")) {
                                guard let selectedPort = UInt16(port), selectedPort > 0 else { return }
                                let input = ChatCallingInput(registrar: registrar, username: username, password: password,
                                                             port: selectedPort, realm: realm)
                                clearDraft()
                                perform(.connect(input))
                            }.disabled(busy || registrar.isEmpty || username.isEmpty || password.isEmpty || (UInt16(port) ?? 0) == 0)
                        }
                    }
                }
            }
            .navigationTitle(localized(setupOnly ? "Phone settings" : "Phone calls"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(localized("Done")) { number = ""; clearDraft(); dismiss() }
                    .accessibilityIdentifier(setupOnly ? "fax-connection-done" : "phone-settings-done")
            } }
            .task { perform(.load) }
            .sheet(isPresented: $showsActivation, onDismiss: { perform(.load) }) { RecoveryEmailView() }
            .sheet(isPresented: $showsConnection, onDismiss: { perform(.load) }) {
                ChatCallingView(chatID: chatID, setupOnly: true)
            }
            .onDisappear {
                generation = UUID()
                operation?.cancel()
                busy = false
                clearDraft()
                calling = nil
            }
            .onChange(of: state.sessionAuthorizationContextID) {
                generation = UUID(); operation?.cancel(); clearDraft(); number = ""
                showsActivation = false; showsConnection = false; dismiss()
            }
        }
    }

    private func registrationText(_ registration: ChatCalling.Registration) -> String {
        switch registration {
        case .notConnected: localized("No calling account connected.")
        case .unavailable: localized("Calling is unavailable. Reconnect your account.")
        case .connecting: localized("Connecting to provider…")
        case .reconnecting: localized("Reconnecting…")
        case .registered: localized("Provider connected")
        }
    }

    private func clearDraft() { registrar = ""; username = ""; password = ""; port = "5061"; realm = "" }

    private func perform(_ action: ChatCallingAction) {
        guard !busy else { return }
        let admitted = generation
        let context = state.sessionAuthorizationContextID
        busy = true
        failure = nil
        operation = Task {
            defer { if generation == admitted { busy = false } }
            do {
                let result = try await state.chatCalling(chatID: chatID, action: action)
                guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                calling = result
                if !result.canManage { clearDraft() }
            } catch {
                guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                calling = nil
                clearDraft()
                failure = localized("Couldn’t update phone status. Refresh status before making changes.")
            }
        }
    }
}


func callingTextStatus(_ status: MessageSIP.Status) -> String {
    switch status {
    case .received: localized("Received")
    case .unconfirmed: localized("Delivery unconfirmed. This text may have been sent. Check the Chat and your provider before sending another text.")
    case .accepted: localized("Accepted by provider")
    case .failed: localized("Delivery failed")
    }
}

struct CallingTextDraft {
    var recipient = ""
    var text = ""
    private(set) var attemptedInput: SIPMessageInput?
    private(set) var status: MessageSIP.Status?
    var input: SIPMessageInput { attemptedInput ?? SIPMessageInput(recipient: recipient, text: text) }

    mutating func begin() -> SIPMessageInput? {
        guard input.isValid, status == nil || status == .unconfirmed else { return nil }
        attemptedInput = input
        status = .unconfirmed
        return input
    }

    mutating func restore(_ pending: PendingMutation?) {
        guard let pending, case let .callingText(saved) = pending.payload else { return }
        recipient = saved.input.recipient
        text = saved.input.text
        attemptedInput = saved.input
        status = .unconfirmed
    }

    mutating func complete(_ status: MessageSIP.Status) { self.status = status }
}

struct CallingTextView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let chatID: ChatLocator
    @State private var calling: ChatCalling?
    @State private var draft = CallingTextDraft()
    @State private var busy = false
    @State private var failure: String?
    @State private var generation = UUID()
    @State private var operation: Task<Void, Never>?
    @State private var confirmsNewText = false
    @State private var needsConnection = false
    @State private var showsConnection = false
    @FocusState private var editingText: Bool

    init(chatID: ChatLocator, recipient: String = "") {
        self.chatID = chatID
        _draft = State(initialValue: CallingTextDraft(recipient: recipient))
    }

    var body: some View {
        Form {
            Section {
                TextField(localized("Phone number or account address"), text: $draft.recipient, prompt: Text(verbatim: "+12025550123"), axis: .vertical)
                    .lineLimit(1...3)
                    .keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("calling-text-recipient")
                    .focused($editingText)
                    .disabled(draft.attemptedInput != nil || busy)
                TextField(localized("Text message"), text: $draft.text, axis: .vertical).lineLimit(3...8)
                    .accessibilityIdentifier("calling-text-body")
                    .focused($editingText)
                    .disabled(draft.attemptedInput != nil || busy)
                if draft.text.utf8.count > 1024 { Text(localized("Text is too long. Shorten it before sending.")) }
                Button(draft.attemptedInput == nil ? localized("Send text") : localized("Retry")) { perform(.send) }
                    .accessibilityIdentifier("calling-text-send")
                    .disabled(busy || !draft.input.isValid ||
                        (draft.status != nil && draft.status != .unconfirmed))
                if busy { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.red) }
                    Text(localized("Your calling provider must support texts. Charges may apply. This is separate from cellular SMS."))
                        .font(.footnote).foregroundStyle(.secondary)
            }
            if needsConnection && draft.attemptedInput == nil {
                Section {
                    if calling?.sipMessageAvailable == true {
                        Text(localized("Ready to send. Review your text, then choose Send text."))
                    } else {
                        Text(localized("Your text stays here while you connect a calling account that supports messages."))
                        if calling?.connection != nil { Text(localized("Text sending is unavailable.")) }
                        Button(localized("Phone settings")) { showsConnection = true }
                            .accessibilityIdentifier("calling-text-connect")
                        Button(localized("Check connection")) { perform(.load) }.disabled(busy)
                    }
                } header: {
                    if calling?.sipMessageAvailable != true { Text(localized("Connect to send")) }
                }
            }
            if let status = draft.status {
                Section {
                    Text(callingTextStatus(status)).accessibilityIdentifier("calling-text-status")
                    Button(localized("New text")) {
                        if status == .unconfirmed { confirmsNewText = true }
                        else { perform(.clear) }
                    }.disabled(busy)
                }
            }
        }
        .accessibilityIdentifier("calling-text-form")
        .navigationTitle(localized("Text message"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(localized("Done")) { editingText = false }
            }
        }
        .task { perform(.load) }
        .sheet(isPresented: $showsConnection, onDismiss: { perform(.load) }) {
            ChatCallingView(chatID: chatID, setupOnly: true)
        }
        .confirmationDialog(callingTextStatus(.unconfirmed), isPresented: $confirmsNewText, titleVisibility: .visible) {
            Button(localized("New text"), role: .destructive) { perform(.clear) }
            Button(localized("Cancel"), role: .cancel) {}
        }
        .onDisappear { if !showsConnection { clear() } }
        .onChange(of: state.sessionAuthorizationContextID) { clear(); dismiss() }
        .onChange(of: state.unavailableChatIDs) { if state.isChatUnavailable(chatID) { clear(); dismiss() } }
    }

    private enum Action { case load, send, clear }

    private func clear() {
        generation = UUID(); operation?.cancel(); busy = false
        draft = CallingTextDraft(); calling = nil; failure = nil; showsConnection = false
    }

    private func perform(_ action: Action) {
        guard !busy else { return }
        if action == .send && draft.attemptedInput == nil && calling?.sipMessageAvailable != true {
            guard draft.input.isValid else { return }
            needsConnection = true
            perform(.load)
            return
        }
        let admitted = generation
        let context = state.sessionAuthorizationContextID
        let input = action == .send ? draft.begin() : nil
        if action == .send && input == nil { return }
        busy = true
        failure = nil
        operation = Task {
            defer { if generation == admitted { busy = false } }
            do {
                switch action {
                case .load:
                    let status = try await state.chatCalling(chatID: chatID)
                    let pending = try await state.pendingCallingText(chatID: chatID)
                    guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                    calling = status
                    draft.restore(pending)
                case .send:
                    guard let input else { return }
                    let message = try await state.sendCallingText(chatID: chatID, input: input)
                    guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                    draft.complete(message.sip?.status ?? .unconfirmed)
                case .clear:
                    try await state.discardCallingText(chatID: chatID)
                    guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                    draft = CallingTextDraft()
                }
            } catch {
                guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                if state.isChatUnavailable(chatID) || !state.isAuthenticated { clear(); dismiss(); return }
                if action == .load { calling = nil }
                failure = (error as? BasstokAPIError)?.localizedDescription ?? localized("Check your connection and try again.")
            }
        }
    }
}


private struct ScheduledSendsView: View {
    @Environment(AppState.self) private var state
    let chatID: ChatLocator
    let available: () -> Bool
    @State private var values: [ScheduledBatch] = []
    @State private var busy = true
    @State private var failed = false
    @State private var active = false
    @State private var operationID: UUID?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        List {
            if available() {
                ForEach(values) { scheduled in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: scheduled.requests.first?.request.message?.body ?? "").font(.headline).lineLimit(4)
                        if scheduled.cancelledAt != nil { Text(localized("Cancelled")).foregroundStyle(.secondary) }
                        else if scheduled.completedAt != nil {
                            // Success certifies the saved Chat Message, not peer delivery/read.
                            Text(localized(scheduled.results.count == scheduled.requests.count &&
                                scheduled.results.allSatisfy { (200..<300).contains($0.status) } ? "Sent" : "Couldn’t send."))
                                .foregroundStyle(.secondary)
                        }
                        else if scheduled.pausedAt != nil { Text(localized("Paused")).foregroundStyle(.secondary) }
                        else if let date = scheduled.sendAt { Text(date, format: .dateTime.weekday().month().day().hour().minute()).font(.footnote) }
                        if scheduled.completedAt == nil, scheduled.cancelledAt == nil {
                            Button(localized("Cancel send"), role: .destructive) {
                                refresh(cancelling: scheduled.id)
                            }.disabled(busy).accessibilityIdentifier("message-schedule-cancel-" + scheduled.id)
                        }
                    }.padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("message-schedule-row-" + scheduled.id)
                }
                if busy { ProgressView().accessibilityIdentifier("message-schedules-loading") }
                else if failed {
                    Text(localized("Couldn’t refresh scheduled messages.")).foregroundStyle(.secondary)
                    // Reconcile an uncertain cancellation by reading, never replaying it.
                    Button(localized("Try again")) { refresh() }
                        .accessibilityIdentifier("message-schedules-retry")
                }
            }
        }
        .overlay {
            if available(), values.isEmpty && !busy && !failed {
                ContentUnavailableView(localized("No scheduled messages"), systemImage: "clock")
            }
        }
        .navigationTitle(localized("Scheduled messages"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !Task.isCancelled, available() else { return }
            active = true; busy = false
            if let task = refresh() { await task.value }
        }
        .refreshable { if let task = refresh() { await task.value } }
        .onChange(of: available()) { _, current in if !current { invalidate() } }
        .onDisappear { invalidate() }
    }

    @discardableResult private func refresh(cancelling id: String? = nil) -> Task<Void, Never>? {
        guard !Task.isCancelled, active, available(), !busy else { return nil }
        if let id {
            guard values.contains(where: { $0.id == id && $0.completedAt == nil && $0.cancelledAt == nil }) else { return nil }
        }
        let openingOperation = UUID()
        operationID = openingOperation
        busy = true; failed = false
        let task = Task { @MainActor in
            defer {
                if operationID == openingOperation { busy = false; operation = nil; operationID = nil }
            }
            do {
                guard isCurrent(openingOperation) else { return }
                if let id {
                    try await state.cancelScheduledSend(id: id)
                    guard isCurrent(openingOperation) else { return }
                }
                let loaded = try await state.scheduledChatMessages(chatID: chatID)
                guard isCurrent(openingOperation) else { return }
                values = loaded
            } catch {
                if isCurrent(openingOperation) { failed = true }
            }
        }
        operation = task
        return task
    }

    private func isCurrent(_ id: UUID) -> Bool {
        active && operationID == id && available() && !Task.isCancelled
    }

    private func invalidate() {
        active = false; operationID = nil
        operation?.cancel(); operation = nil
        values = []; busy = false; failed = false
    }
}


private struct ChatPhoneView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let chatID: ChatLocator
    @State private var phone: ChatPhone?
    @State private var busy = false
    @State private var failure: String?
    @State private var setup = false
    @State private var number = ""
    @State private var apiKey = ""
    @State private var publicKey = ""
    @State private var consent = false
    @State private var recipient = ""
    @State private var text = ""
    @State private var sendID = StableIdentity.uuid()
    @State private var attempted = false
    @State private var result: String?
    @State private var operation: Task<Void, Never>?
    @State private var confirmingConnectionID: String?
    @State private var confirmsReceiving = false
    @State private var generation = UUID()

    var body: some View {
        ZStack {
            Form {
                Section {
                    if busy { ProgressView() }
                    if let failure { Text(failure).foregroundStyle(.red).accessibilityIdentifier("chat-sms-error") }
                    Button(localized("Refresh status")) { perform(.load) }.disabled(busy)
                        .accessibilityIdentifier("chat-sms-refresh")
                    if let phone {
                        if let number = phone.number { Text(verbatim: number) }
                        Text(smsReceiveText(phone.receiveState))
                        if phone.canManage, phone.number != nil, let receiving = phone.setup {
                            switch receiving.state {
                            case .available:
                                Button(localized("Configure receiving")) {
                                    confirmingConnectionID = phone.configurableConnectionID
                                    confirmsReceiving = confirmingConnectionID != nil
                                }.disabled(busy)
                            case .sharedProfile:
                                Text(localized("This text setup is shared with other numbers. Create a separate messaging profile for this number in Telnyx."))
                            case .providerAction:
                                Text(localized("Finish activating this number and its messaging profile in Telnyx."))
                            case .unavailable:
                                Text(localized("Receiving setup could not be checked. Try again."))
                            case .configured:
                                EmptyView()
                            }
                            Link(localized("Open Telnyx"), destination: URL(string: "https://portal.telnyx.com/")!)
                        }
                        if phone.canManage, phone.number != nil, let webhook = phone.webhookURL {
                            DisclosureGroup(localized("Details")) {
                                Text(verbatim: webhook).textSelection(.enabled)
                            }
                        }
                        if !phone.canSend { Text(localized("Text sending is unavailable.")) }
                    }
                }
                if phone?.canSend == true {
                    Section(localized("Text message")) {
                        Text(localized("Telnyx reports sending enabled. This does not confirm delivery; check each text’s status."))
                        TextField(localized("To"), text: $recipient).keyboardType(.phonePad)
                        TextField(localized("Text message"), text: $text, axis: .vertical).lineLimit(3...8)
                        Button(localized("Send text")) { send() }
                            .disabled(busy || attempted || recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.disabled(attempted)
                }
                if let result { Section { Text(result) } }
                if phone?.canManage == true {
                    Section {
                        DisclosureGroup(localized("Connect a phone number"), isExpanded: $setup) {
                            Text(localized("Use a number in your own Telnyx account. You pay Telnyx directly; Basstok does not purchase numbers. All Chat participants can send texts using this account and see texts admitted during their participation."))
                            LabeledContent(localized("Phone number")) {
                                TextField(localized("Required"), text: $number).keyboardType(.phonePad)
                                    .accessibilityIdentifier("chat-sms-setup-number")
                            }
                            LabeledContent(localized("Telnyx API key")) {
                                SecureField(localized("Required"), text: $apiKey)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .accessibilityIdentifier("chat-sms-setup-key")
                            }
                            LabeledContent(localized("Telnyx public key")) {
                                TextField(localized("Required"), text: $publicKey)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .accessibilityIdentifier("chat-sms-setup-public-key")
                            }
                            Toggle(localized("I authorize Chat participants to use my Telnyx account for texts and charges."), isOn: $consent)
                                .accessibilityIdentifier("chat-sms-setup-consent")
                            Button(localized("Connect phone number")) {
                                let input = ChatPhoneInput(number: number, apiKey: apiKey, publicKey: publicKey)
                                apiKey = ""
                                publicKey = ""
                                perform(.connect(input))
                            }.disabled(busy || !consent || number.isEmpty || apiKey.isEmpty || publicKey.isEmpty)
                                .accessibilityIdentifier("chat-sms-connect")
                        }
                        if phone?.number != nil {
                            Button(localized("Disconnect phone number"), role: .destructive) { perform(.remove) }
                                .disabled(busy)
                        }
                    }
                }
            }
            .navigationTitle(localized("Text messages"))
            .navigationBarTitleDisplayMode(.inline)
            .task { perform(.load) }
            .confirmationDialog(localized("Move incoming texts to this Chat? This replaces the current receiving integration, including backup delivery."),
                                isPresented: $confirmsReceiving, titleVisibility: .visible) {
                Button(localized("Move incoming texts"), role: .destructive) {
                    guard let selected = confirmingConnectionID, selected == phone?.configurableConnectionID else { return }
                    perform(.configure(selected))
                }
                Button(localized("Cancel"), role: .cancel) { confirmingConnectionID = nil }
            }
            .onChange(of: state.sessionAuthorizationContextID) {
                generation = UUID()
                operation?.cancel()
                phone = nil
                apiKey = ""
                publicKey = ""
                confirmingConnectionID = nil
                confirmsReceiving = false
                dismiss()
            }
            .onChange(of: state.unavailableChatIDs) { if state.isChatUnavailable(chatID) { dismiss() } }
            .onDisappear {
                generation = UUID()
                operation?.cancel()
                busy = false
                confirmingConnectionID = nil
                confirmsReceiving = false
                phone = nil
                apiKey = ""
                publicKey = ""
                number = ""
                recipient = ""
                text = ""
                result = nil
            }
        }
    }

    private func perform(_ action: ChatPhoneAction) {
        guard !busy else { return }
        busy = true
        confirmingConnectionID = nil
        confirmsReceiving = false
        let admitted = generation
        let context = state.sessionAuthorizationContextID
        operation = Task {
            guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
            await load(action, admitted: admitted, context: context)
        }
    }

    private func load(_ action: ChatPhoneAction, admitted: UUID, context: UUID) async {
        busy = true
        failure = nil
        defer { if generation == admitted { busy = false } }
        do {
            let value = try await state.chatPhone(chatID: chatID, action: action)
            try Task.checkCancellation()
            guard generation == admitted, context == state.sessionAuthorizationContextID else { return }
            phone = value
        }
        catch {
            guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
            phone = nil
            apiKey = ""
            publicKey = ""
            failure = localized("Couldn’t update phone status. Refresh status before making changes.")
            if state.isChatUnavailable(chatID) || !state.isAuthenticated { dismiss(); return }
            if case .configure = action {
                let refreshed = try? await state.chatPhone(chatID: chatID)
                guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                phone = refreshed
            }
        }
    }

    private func send() {
        guard !busy, !attempted, phone?.canSend == true else { return }
        attempted = true
        busy = true
        let input = SMSInput(recipient: recipient, body: text)
        let admitted = generation
        let context = state.sessionAuthorizationContextID
        operation = Task {
            defer { if generation == admitted { busy = false } }
            guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
            do {
                let message = try await state.sendSMS(chatID: chatID, id: sendID, input: input)
                try Task.checkCancellation()
                guard generation == admitted, context == state.sessionAuthorizationContextID else { return }
                result = message.sms.map { smsStatusText($0.status) } ?? smsStatusText(.unconfirmed)
            } catch {
                guard generation == admitted, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                if error is CancellationError { phone = nil; return }
                if let error = error as? BasstokAPIError, [401, 403, 404].contains(error.status) {
                    phone = nil
                    apiKey = ""
                    publicKey = ""
                    result = localized("Text sending is unavailable.")
                } else { result = smsStatusText(.unconfirmed) }
            }
        }
    }
}

// Disposable selection belongs to the
// existing composer, not a schedule. Only explicit Send freezes an API attempt.
struct ChatSendLaterSelection: Equatable {
    enum Input: Equatable { case date, text }
    let id: UUID
    let context: ChatEditingBuffers.Context
    var date: Date
    var input: Input = .date

    func matches(_ other: Self?) -> Bool { other?.id == id && other?.context == context }
}

struct ChatScheduledTextAttempt: Equatable {
    let id: String
    let context: ChatEditingBuffers.Context
    let openingID: UUID
    let body: String
    let sendAt: Date

    init?(selection: ChatSendLaterSelection, context: ChatEditingBuffers.Context,
          body: String, hasAttachment: Bool, hasReply: Bool, now: Date = Date()) {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selection.context == context, !hasAttachment, !hasReply, !body.isEmpty,
              selection.date.timeIntervalSince1970.isFinite, selection.date > now else { return nil }
        id = StableIdentity.uuid()
        self.context = context; openingID = selection.id; self.body = body; sendAt = selection.date
    }
}


// SwiftUI's key handler has no marked-text state. Keep hardware submission on
// this editor's responder so an IME's Return remains candidate confirmation.
struct ChatTextInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let editingContext: ChatEditingBuffers.Context?
    let editable: Bool
    // Audio covers this same mounted editor. Retain its existing responder and
    // keyboard, while preventing covered text edits or submission.
    var audioAuthoring = false
    var showsAudioHint = false
    var dateInput: ChatSendLaterSelection? = nil
    var dateChanged: (ChatSendLaterSelection, Date) -> Void = { _, _ in }
    var textRequested: (ChatSendLaterSelection) -> Void = { _ in }
    var fieldIdentifier = "message-field"
    let send: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.accessibilityIdentifier = fieldIdentifier
        view.delegate = context.coordinator
        view.hardwareSend = { [weak coordinator = context.coordinator] view in coordinator?.submit(view) }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.requestText(_:)))
        tap.isEnabled = false
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false; tap.delaysTouchesEnded = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        context.coordinator.textTap = tap
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        let coordinator = context.coordinator
        let changedContext = coordinator.parent.editingContext != editingContext
        coordinator.parent = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        view.isEditable = editable && context.environment.isEnabled
        view.audioAuthoring = audioAuthoring
        view.showsAudioHint = showsAudioHint
        view.textColor = audioAuthoring ? .clear : .label
        view.tintColor = showsAudioHint || audioAuthoring ? .clear : nil
        // Ordinary redraws never replace composition or selection. A privacy/
        // owner change must also clear marked text rather than leave it visible.
        if changedContext || !view.isEditable {
            view.unmarkText()
            if view.text != text {
                view.text = text
            }
        } else if view.markedTextRange == nil, view.text != text {
            let selection = view.selectedRange
            view.text = text
            let start = min(selection.location, (text as NSString).length)
            view.selectedRange = NSRange(location: start, length: min(selection.length, (text as NSString).length - start))
        }
        let font = UIFont.preferredFont(forTextStyle: .body)
        if view.font != font { view.font = font; view.placeholder.font = font }
        view.setExpanded(focused && !audioAuthoring)
        coordinator.updateDateInput(view)
        view.setNeedsLayout()
        view.wantsFocus = focused && view.isEditable
        if view.wantsFocus, view.window != nil, !view.isFirstResponder {
            view.becomeFirstResponder()
        }
        else if !view.wantsFocus, view.isFirstResponder { view.resignFirstResponder() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TextView, context: Context) -> CGSize? {
        uiView.composerSize(width: proposal.width ?? 240, expanded: focused && !audioAuthoring)
    }

    static func dismantleUIView(_ view: TextView, coordinator: Coordinator) {
        coordinator.active = false
        coordinator.clearDateInput(view, reload: false)
        if let tap = coordinator.textTap { view.removeGestureRecognizer(tap) }
        coordinator.textTap = nil
        view.delegate = nil
        view.hardwareSend = nil
        view.wantsFocus = false
        view.resignFirstResponder()
        view.text = ""
    }

    final class TextView: UITextView {
        let placeholder = UILabel()
        var wantsFocus = false
        var audioAuthoring = false
        var showsAudioHint = false
        var hardwareSend: ((TextView) -> Void)?


        override func insertText(_ text: String) {
            guard !audioAuthoring else { return }
            super.insertText(text)
        }

        override func deleteBackward() {
            guard !audioAuthoring else { return }
            super.deleteBackward()
        }

        override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
            guard !audioAuthoring else { return }
            super.setMarkedText(markedText, selectedRange: selectedRange)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            !audioAuthoring && super.point(inside: point, with: event)
        }

        init() {
            super.init(frame: .zero, textContainer: nil)
            backgroundColor = .clear
            font = .preferredFont(forTextStyle: .body)
            adjustsFontForContentSizeCategory = true
            textColor = .label
            textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
            textContainer.lineFragmentPadding = 0
            keyboardType = .default
            returnKeyType = .default
            allowsEditingTextAttributes = false
            accessibilityIdentifier = "message-field"
            accessibilityLabel = localized("Message")
            placeholder.text = localized("Message")
            placeholder.font = font
            placeholder.textColor = .placeholderText
            placeholder.isAccessibilityElement = false
            addSubview(placeholder)
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            setExpanded(false)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, wantsFocus {
                becomeFirstResponder()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            placeholder.isHidden = audioAuthoring || showsAudioHint || !text.isEmpty
            placeholder.frame = CGRect(x: textContainerInset.left, y: textContainerInset.top,
                width: max(0, bounds.width - textContainerInset.left - textContainerInset.right),
                height: font?.lineHeight ?? 22)
        }

        func setExpanded(_ expanded: Bool) {
            let maximumLines = expanded ? 0 : 1
            guard textContainer.maximumNumberOfLines != maximumLines else { return }
            let selection = selectedRange
            textContainer.maximumNumberOfLines = maximumLines
            textContainer.lineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
            isScrollEnabled = expanded
            if selection.location != NSNotFound, selectedRange != selection { selectedRange = selection }
            if !expanded { setContentOffset(.zero, animated: false) }
            else if selection.location != NSNotFound, !bounds.isEmpty { scrollRangeToVisible(selection) }
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }

        func composerSize(width: CGFloat, expanded: Bool) -> CGSize {
            let width = width.isFinite ? max(1, width) : 240
            let line = font?.lineHeight ?? 22
            let insets = textContainerInset.top + textContainerInset.bottom
            let height = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            return CGSize(width: width, height: min(max(line + insets, height), line * (expanded ? 5 : 1) + insets))
        }

        override var keyCommands: [UIKeyCommand]? {
            let inherited = super.keyCommands ?? []
            guard isEditable, markedTextRange == nil else { return inherited }
            let commands = [
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(submitFromHardware)),
                UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(submitFromHardware)),
                UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(insertHardwareNewline)),
                UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(insertHardwareNewline)),
            ]
            commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
            return commands + inherited.filter { existing in
                !commands.contains { $0.input == existing.input && $0.modifierFlags == existing.modifierFlags }
            }
        }

        @objc func submitFromHardware(_ command: UIKeyCommand) {
            guard isEditable, markedTextRange == nil else { return }
            hardwareSend?(self)
        }

        @objc func insertHardwareNewline(_ command: UIKeyCommand) {
            guard isEditable, markedTextRange == nil else { return }
            insertText("\n")
            // Programmatic insertion must publish before a SwiftUI redraw can
            // restore the previous binding. It is an edit, never submission.
            delegate?.textViewDidChange?(self)
        }
    }

    @MainActor final class DateInputView: UIInputView {
        let selection: ChatSendLaterSelection
        let picker = UIDatePicker()

        init(selection: ChatSendLaterSelection, fittingWidth: CGFloat) {
            self.selection = selection
            super.init(frame: .zero, inputViewStyle: .keyboard)
            allowsSelfSizing = true
            picker.datePickerMode = .dateAndTime
            picker.preferredDatePickerStyle = .wheels
            picker.minimumDate = Date()
            picker.date = selection.date
            picker.accessibilityIdentifier = "message-schedule-date"
            picker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(picker)
            NSLayoutConstraint.activate([
                picker.leadingAnchor.constraint(equalTo: leadingAnchor),
                picker.trailingAnchor.constraint(equalTo: trailingAnchor),
                picker.topAnchor.constraint(equalTo: topAnchor),
                picker.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
            // Give UIKit a content-sized input at initial admission. Self-sizing
            // remains responsible for later fitting; a zero root frame is not
            // the wheel's measured size. UIKit owns the presented position.
            let width = fittingWidth.isFinite && fittingWidth > 0 ? fittingWidth : picker.bounds.width
            frame = CGRect(origin: .zero, size: systemLayoutSizeFitting(CGSize(width: width, height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel))
            autoresizingMask = .flexibleWidth
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ChatTextInput
        var updating = false
        var active = true
        weak var textTap: UITapGestureRecognizer?
        private weak var input: TextView?
        private(set) var dateView: DateInputView?
        init(_ parent: ChatTextInput) { self.parent = parent }

        func clearDateInput(_ view: TextView, reload: Bool = true) {
            textTap?.isEnabled = false
            dateView?.picker.removeTarget(self, action: #selector(changeDate(_:)), for: .valueChanged)
            let installed = dateView != nil && view.inputView === dateView
            dateView = nil
            if installed {
                view.inputView = nil
                if active, reload, view.isFirstResponder { view.reloadInputViews() }
            }
        }

        func updateDateInput(_ view: TextView) {
            input = view
            guard active, parent.editable, view.isEditable,
                  let choice = parent.dateInput, choice.context == parent.editingContext, choice.input == .date else {
                clearDateInput(view); return
            }
            // Never discard an IME's marked text to show a wheel. The existing
            // text-change callback can present it after composition completes.
            guard view.markedTextRange == nil else { return }
            if let dateView, dateView.selection.matches(choice), view.inputView === dateView {
                textTap?.isEnabled = true
                if dateView.picker.date != choice.date { dateView.picker.setDate(choice.date, animated: false) }
                return
            }
            clearDateInput(view, reload: false)
            let selected = DateInputView(selection: choice, fittingWidth: view.window?.bounds.width ?? view.bounds.width)
            selected.picker.addTarget(self, action: #selector(changeDate(_:)), for: .valueChanged)
            dateView = selected
            view.inputView = selected
            textTap?.isEnabled = true
            if view.isFirstResponder { view.reloadInputViews() }
        }

        @objc func changeDate(_ picker: UIDatePicker) {
            guard active, !updating, parent.editable, let input, input.isEditable,
                  input.markedTextRange == nil, let selected = dateView,
                  picker === selected.picker, input.inputView === selected,
                  selected.selection.matches(parent.dateInput), parent.dateInput?.input == .date,
                  selected.selection.context == parent.editingContext else { return }
            parent.dateChanged(selected.selection, picker.date)
        }

        @objc func requestText(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended, tap === textTap, active, !updating, parent.editable,
                  let input, input.isEditable, let choice = parent.dateInput,
                  choice.context == parent.editingContext, choice.input == .date else { return }
            parent.textRequested(choice)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === textTap || otherGestureRecognizer === textTap
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            !parent.audioAuthoring
        }

        func textViewDidChange(_ textView: UITextView) {
            guard active, !updating, parent.editable, !parent.audioAuthoring else { return }
            if parent.text != textView.text { parent.text = textView.text }
            textView.setNeedsLayout()
            if let view = textView as? TextView {
                updateDateInput(view)
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if active, !updating { parent.focused = true }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard active, !updating, parent.dateInput?.input == .date,
                  textView.markedTextRange == nil, let view = textView as? TextView else { return }
            updateDateInput(view)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if active, !updating { parent.focused = false }
        }

        func submit(_ textView: TextView) {
            guard active, !updating, parent.editable, !parent.audioAuthoring,
                  textView.isEditable, textView.markedTextRange == nil else { return }
            // Edits reach the binding through the delegate; never republish an
            // old native draft after the button has already cleared it. Clear
            // this editor synchronously after acceptance, before key repeat.
            if parent.send() {
                updating = true
                textView.text = parent.text
                textView.setNeedsLayout()
                updating = false
            }
        }
    }
}


// One stable hosting root keeps history/proxy/composer together. The outer
// ChatDetail retains navigation, presentation and the full-screen media route.
@MainActor struct ChatKeyboardViewport<Contents: View>: UIViewControllerRepresentable {
    let content: Contents

    init(@ViewBuilder content: () -> Contents) { self.content = content() }

    func makeUIViewController(context: Context) -> ChatKeyboardViewportController {
        let controller = ChatKeyboardViewportController(root: root(environment: context.environment))
        controller.loadViewIfNeeded()
        return controller
    }

    func updateUIViewController(_ controller: ChatKeyboardViewportController, context: Context) {
        controller.update(root: root(environment: context.environment))
    }

    private func root(environment: EnvironmentValues) -> AnyView {
        AnyView(content.environment(\.self, environment))
    }

    static func dismantleUIViewController(_ controller: ChatKeyboardViewportController, coordinator: ()) {
        controller.close()
    }
}

@MainActor final class ChatKeyboardViewportController: UIViewController {
    private let host: UIHostingController<AnyView>
    private var hostBottom: NSLayoutConstraint?
    private weak var owningWindow: UIWindow?
    private var keyboardFrame: CGRect?

    init(root: AnyView) {
        host = UIHostingController(rootView: root)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "chat-keyboard-viewport"
        view.accessibilityContainerType = .semanticGroup
        // One local keyboard reservation. A represented controller's layout
        // guide and its outer SwiftUI keyboard safe area diverge on navigation
        // return; the native frame notification remains in screen coordinates.
        host.safeAreaRegions = []
        // Auto Layout must see size changes when an attachment enters the editor.
        host.sizingOptions = .intrinsicContentSize
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        let bottom = host.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        hostBottom = bottom
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            bottom,
            host.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        ])
        host.didMove(toParent: self)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
            name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
    }

    func update(root: AnyView) {
        host.rootView = root
    }

    @objc private func keyboardFrameChanged(_ notification: Notification) {
        bindWindow()
        guard host.parent === self, let window = owningWindow, window.isKeyWindow,
              let screen = notification.object as? UIScreen, screen === window.windowScene?.screen,
              (notification.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? NSNumber)?.boolValue != false,
              let value = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        let frame = value.cgRectValue
        guard frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite, frame.width >= 0, frame.height >= 0 else { return }
        keyboardFrame = frame
        updateKeyboardGeometry()
        guard notification.name == UIResponder.keyboardWillChangeFrameNotification,
              let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double,
              duration.isFinite, duration > 0 else { view.layoutIfNeeded(); return }
        let curve = (notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 0
        UIView.animate(withDuration: duration, delay: 0,
            options: [UIView.AnimationOptions(rawValue: curve << 16), .beginFromCurrentState]) {
            self.view.layoutIfNeeded()
        }
    }

    private func bindWindow() {
        guard let window = view.window, window !== owningWindow else { return }
        owningWindow = window
        keyboardFrame = nil
    }

    private func updateKeyboardGeometry() {
        guard host.parent === self, let bottom = hostBottom else { return }
        let safe = view.safeAreaLayoutGuide.layoutFrame
        var inset: CGFloat = 0
        if let frame = keyboardFrame, let window = owningWindow, let screen = window.windowScene?.screen {
            let inWindow = window.convert(frame, from: screen.coordinateSpace)
            let local = view.convert(frame, from: screen.coordinateSpace)
            let overlap = local.intersection(safe)
            // Like the default docked keyboard guide, leave floating keyboards
            // to native text scrolling rather than collapsing the whole Chat.
            if inWindow.minX <= window.bounds.minX, inWindow.maxX >= window.bounds.maxX,
               inWindow.maxY >= window.bounds.maxY, !overlap.isNull, overlap.height > 0 {
                inset = max(0, safe.maxY - max(safe.minY, overlap.minY))
            }
        }
        guard bottom.constant != -inset else { return }
        bottom.constant = -inset
        view.setNeedsLayout()
    }

    func close() {
        NotificationCenter.default.removeObserver(self)
        keyboardFrame = nil; owningWindow = nil; hostBottom = nil
        // Release the existing SwiftUI editor/State and its native delegates on
        // actual removal; no additional draft or attachment owner survives it.
        host.rootView = AnyView(EmptyView())
        if host.parent != nil {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        bindWindow()
        updateKeyboardGeometry()
    }


    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        bindWindow()
        updateKeyboardGeometry()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateKeyboardGeometry()
    }

}

// Shared native input surface only; each caller supplies its existing controls,
// text input and explicit send action under its own draft/attachment owner.
struct MessageComposerBar<Content: View>: View {
    let expanded: Bool
    var showsBackground = true
    var audioCapsule: Namespace.ID? = nil
    var audioGeometryID: UUID? = nil
    @ViewBuilder var content: Content

    var body: some View {
        MessageComposerLayout(expanded: expanded) { content }
            .padding(6)
            .background {
                if showsBackground {
                    if let audioCapsule, let audioGeometryID, !expanded {
                        Capsule().fill(.regularMaterial)
                            .overlay { Capsule().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5) }
                            .matchedGeometryEffect(id: audioGeometryID, in: audioCapsule)
                            .padding(.leading, 58)
                    } else if let audioCapsule, let audioGeometryID {
                        RoundedRectangle(cornerRadius: 22).fill(.regularMaterial)
                            .matchedGeometryEffect(id: audioGeometryID, in: audioCapsule)
                    } else {
                        RoundedRectangle(cornerRadius: 22).fill(Color(uiColor: .secondarySystemBackground))
                    }
                }
            }
            .padding(.trailing, audioCapsule == nil ? 0 : 6)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
    }
}


// Shared input geometry only; callers retain their distinct draft/send owners.
struct MessageComposerLayout: Layout {
    let expanded: Bool

    private func measurements(_ proposal: ProposedViewSize, subviews: Subviews) -> (
        size: CGSize, input: CGSize, attachment: CGSize, actions: CGSize
    ) {
        let attachment = subviews[0].sizeThatFits(.unspecified)
        let actions = subviews[2].sizeThatFits(.unspecified)
        let width = proposal.width ?? attachment.width + actions.width + 160
        let inputWidth = expanded ? width : max(0, width - attachment.width - actions.width - 16)
        let input = subviews[1].sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
        let controlHeight = max(attachment.height, actions.height)
        let height = expanded ? input.height + controlHeight + 4 : max(input.height, controlHeight)
        return (CGSize(width: width, height: height), input, attachment, actions)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measurements(proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measurements(ProposedViewSize(width: bounds.width, height: nil), subviews: subviews)
        let controlHeight = max(measured.attachment.height, measured.actions.height)
        let controlsTop = expanded ? bounds.minY + measured.input.height + 4 : bounds.midY - controlHeight / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: controlsTop + (controlHeight - measured.attachment.height) / 2),
            anchor: .topLeading, proposal: ProposedViewSize(measured.attachment))
        subviews[1].place(at: CGPoint(x: expanded ? bounds.minX : bounds.minX + measured.attachment.width + 8,
            y: expanded ? bounds.minY : bounds.midY - measured.input.height / 2),
            anchor: .topLeading, proposal: ProposedViewSize(width: expanded ? bounds.width : measured.input.width,
                height: measured.input.height))
        subviews[2].place(at: CGPoint(x: bounds.maxX - measured.actions.width,
            y: controlsTop + (controlHeight - measured.actions.height) / 2),
            anchor: .topLeading, proposal: ProposedViewSize(measured.actions))
    }
}



// The navigation entry owns this one transient handle, not the composer subtree.
// AppState still owns staged files; only its existing discard/send paths release
// or transfer them. Child routes borrow this object weakly and cannot keep an
// abandoned workspace alive through a delayed picker/staging completion.
@MainActor @Observable
final class ChatAttachmentEditing {
    @MainActor private final class Retained {
        private(set) var attachment: UploadAttachment?
        let discard: @MainActor @Sendable (UploadAttachment) async -> Void

        init(_ attachment: UploadAttachment,
             discard: @escaping @MainActor @Sendable (UploadAttachment) async -> Void) {
            self.attachment = attachment
            self.discard = discard
        }

        func take() -> UploadAttachment? {
            defer { attachment = nil }
            return attachment
        }

        deinit {
            // Copy Sendable values, never escape the dying owner into the task.
            if let attachment {
                let discard = discard
                Task { await discard(attachment) }
            }
        }
    }

    private var context: ChatEditingBuffers.Context?
    private var retained: Retained?
    private var retainedAudio: AudioAttachmentRecorder?
    private var retainedAudioAdmission: AudioAttachmentAdmission?
    private var sendingAudio = false
    private(set) var audioGeometryID = UUID()
    private(set) var sentAudioGeometry: (attachmentID: String, id: UUID)?
    @ObservationIgnored private var audioOperation: Task<Void, Never>?

    func audio(for context: ChatEditingBuffers.Context?) -> AudioAttachmentRecorder? {
        isBound(to: context) && !sendingAudio ? retainedAudio : nil
    }

    private func retainAudio(_ recorder: AudioAttachmentRecorder, admission: AudioAttachmentAdmission) -> Bool {
        guard retainedAudio == nil, isBound(to: admission.context) else { return false }
        retainedAudio = recorder; retainedAudioAdmission = admission
        return true
    }

    private func audioIsCurrent(_ recorder: AudioAttachmentRecorder, admission: AudioAttachmentAdmission, state: AppState) -> Bool {
        retainedAudio === recorder && isBound(to: admission.context) && admission.isCurrent(in: state)
    }

    @discardableResult func openAudio(_ recorder: AudioAttachmentRecorder, admission: AudioAttachmentAdmission,
                                     state: AppState) -> Bool {
        guard audioOperation == nil, admission.isCurrent(in: state) else { return false }
        return retainAudio(recorder, admission: admission)
    }

    @discardableResult func startAudio(state: AppState) -> Task<Void, Never>? {
        guard let recorder = retainedAudio, let admission = retainedAudioAdmission,
              recorder.canStart, audioOperation == nil,
              audioIsCurrent(recorder, admission: admission, state: state) else { return nil }
        let operation = Task { [weak self] in
            defer { self?.finishAudioOperation(recorder) }
            do { try await recorder.start(scope: admission.scope,
                isCurrent: { [weak self, weak state, weak recorder] in
                    guard let state, let recorder else { return false }
                    return self?.audioIsCurrent(recorder, admission: admission, state: state) == true
                }) } catch { }
        }
        audioOperation = operation
        return operation
    }

    @discardableResult func sendAudio(state: AppState) -> Task<Void, Never>? {
        guard let recorder = retainedAudio, let admission = retainedAudioAdmission,
              case .chat(let chatID) = admission.scope, audioOperation == nil,
              recorder.hasReview || recorder.isPlaying,
              audioIsCurrent(recorder, admission: admission, state: state) else { return nil }
        recorder.stopPreview()
        let assetID = StableIdentity.uuid()
        guard let preview = recorder.messagePreview(id: assetID) else { return nil }
        // The existing send operation draws the final bubble first. Native
        // assembly/staging still belongs to this exact recorder and opening.
        let operation = Task { [weak self] in
            defer { self?.finishAudioOperation(recorder) }
            guard self?.audioIsCurrent(recorder, admission: admission, state: state) == true else { return }
            var staged: UploadAttachment?
            let result = await state.sendMessage(body: "", attachments: [preview.attachment], chatID: chatID,
                audioWaveforms: [assetID: preview.waveform], prepareAttachments: { [weak self] in
                    // The optimistic bubble already exists. Retire review in
                    // the same main-actor turn, without an intervening empty input.
                    if let self {
                        self.sentAudioGeometry = (assetID, self.audioGeometryID)
                        self.audioGeometryID = UUID()
                        self.sendingAudio = true
                    }
                    guard let attachment = await recorder.stage(state: state, id: assetID, retainingReview: true) else { return nil }
                    staged = attachment
                    guard !Task.isCancelled, self?.audioIsCurrent(recorder, admission: admission, state: state) == true else { return nil }
                    return [attachment]
                }, onAdmitted: { [weak self] in
                    self?.releaseAudioPresentation(recorder)
                })
            if result == .admitted { recorder.cancel() }
            if let staged {
                await state.discardStagedAttachment(staged, scope: admission.scope,
                    quarantineConnection: admission.fence.connection)
            }
        }
        audioOperation = operation
        return operation
    }

    private func finishAudioOperation(_ recorder: AudioAttachmentRecorder) {
        if retainedAudio === recorder { audioOperation = nil; sendingAudio = false }
    }

    private func releaseAudioPresentation(_ recorder: AudioAttachmentRecorder) {
        guard retainedAudio === recorder else { return }
        retainedAudio = nil; retainedAudioAdmission = nil; audioOperation = nil; sendingAudio = false
    }

    func validateAudio(in state: AppState) {
        if let admission = retainedAudioAdmission, !admission.isCurrent(in: state) { closeAudio() }
    }

    func suspendAudio() {
        if retainedAudio?.isRecording == true { retainedAudio?.pause() }
        else if retainedAudio?.isPlaying == true { retainedAudio?.stopPreview() }
        else if retainedAudio?.isPreparing == true { retainedAudio?.interruptForCall() }
    }

    func closeAudio() {
        audioOperation?.cancel(); audioOperation = nil
        sendingAudio = false
        retainedAudio?.cancel(); retainedAudio = nil; retainedAudioAdmission = nil
    }

    isolated deinit { audioOperation?.cancel(); retainedAudio?.cancel() }

    func bind(_ context: ChatEditingBuffers.Context?) {
        guard self.context != context else { return }
        retained = nil
        closeAudio()
        sentAudioGeometry = nil; audioGeometryID = UUID()
        self.context = context
    }

    func attachment(for context: ChatEditingBuffers.Context?) -> UploadAttachment? {
        guard let context, self.context == context else { return nil }
        return retained?.attachment
    }

    func isBound(to context: ChatEditingBuffers.Context?) -> Bool {
        context != nil && self.context == context
    }

    @discardableResult
    func replace(_ attachment: UploadAttachment, for context: ChatEditingBuffers.Context,
                 discard: @escaping @MainActor @Sendable (UploadAttachment) async -> Void) -> Bool {
        guard self.context == context else { return false }
        if let current = retained?.attachment, current.id == attachment.id {
            return current == attachment
        }
        retained = Retained(attachment, discard: discard)
        return true
    }

    func take(for context: ChatEditingBuffers.Context) -> UploadAttachment? {
        guard self.context == context else { return nil }
        let attachment = retained?.take()
        retained = nil
        return attachment
    }

    func remove(for context: ChatEditingBuffers.Context) {
        guard self.context == context else { return }
        retained = nil
    }
}


// The parent media route and the existing composer share the same qualified
// context and replacement/discard admission; neither creates another buffer.
@MainActor private func chatEditingContext(state: AppState, chatID: ChatLocator) -> ChatEditingBuffers.Context? {
    guard state.isAuthenticated, !state.accountPresentationUnavailable,
          !state.isChatUnavailable(chatID), let member = state.currentMemberIdentity else { return nil }
    return state.personalPresentation.chatEditingBuffers.context(
        scope: state.personalPresentationScope, member: member, chatID: chatID)
}

@MainActor private func replaceChatEditingAttachment(_ replacement: UploadAttachment, state: AppState,
    chatID: ChatLocator, context: ChatEditingBuffers.Context?, fence: AppState.PresentationPublicationFence,
    owner: ChatAttachmentEditing?) {
    guard !Task.isCancelled, let context, context == chatEditingContext(state: state, chatID: chatID),
          state.canStageAttachment(in: .chat(chatID), admittedUnder: fence),
          owner?.replace(replacement, for: context, discard: { attachment in
              await state.discardStagedAttachment(attachment, scope: .chat(chatID), quarantineConnection: fence.connection)
          }) == true else {
        Task { await state.discardStagedAttachment(replacement, scope: .chat(chatID), quarantineConnection: fence.connection) }
        return
    }
}


// Selection/Use is the send intent only in an already addressed Chat. Keep its
// original session, entry and recipient while the native picker is away.
@MainActor private func canSendSelectedChatAttachment(state: AppState, context: ChatEditingBuffers.Context,
    fence: AppState.PresentationPublicationFence, tab: AppTab, owner: ChatAttachmentEditing?) -> Bool {
    // This predicate is also observed by the Photos presentation. Task-local
    // cancellation belongs to the actual async work, not UI owner validity.
    UIApplication.shared.applicationState != .background &&
        state.selectedTab == tab && context == chatEditingContext(state: state, chatID: context.chatID) &&
        owner?.isBound(to: context) == true && state.isLiveChat(context.chatID) &&
        state.canStageAttachment(in: .chat(context.chatID), admittedUnder: fence)
}

@MainActor private func sendSelectedChatAttachment(_ attachment: UploadAttachment, state: AppState,
    context: ChatEditingBuffers.Context, fence: AppState.PresentationPublicationFence, tab: AppTab,
    owner: ChatAttachmentEditing?) async {
    guard !Task.isCancelled,
          canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner) else {
        await state.discardStagedAttachment(attachment, scope: .chat(context.chatID), quarantineConnection: fence.connection)
        return
    }
    let admission = await state.sendMessage(body: "", attachments: [attachment], chatID: context.chatID)
    if admission == .notAdmitted {
        await state.discardStagedAttachment(attachment, scope: .chat(context.chatID), quarantineConnection: fence.connection)
    }
}


// One scan holds its original result until the presenting sheet has dismissed.
// A callback from this attempt cannot deliver into a replacement attempt.
@MainActor final class ChatDocumentScanAttempt {
    let context: ChatEditingBuffers.Context
    let fence: AppState.PresentationPublicationFence
    private weak var owner: ChatAttachmentEditing?
    private enum Phase: Sendable {
        case capturing
        case awaitingDismissal(Result<ScannedDocument?, any Error>)
        case transferred
        case cancelled
    }
    private var phase = Phase.capturing
    private weak var transferredFile: ScannedDocument?

    init(context: ChatEditingBuffers.Context, fence: AppState.PresentationPublicationFence,
         owner: ChatAttachmentEditing) {
        self.context = context; self.fence = fence; self.owner = owner
    }

    func isCurrent(in state: AppState) -> Bool {
        // Scope admission alone; capturing and staging also require their exact phase.
        !Task.isCancelled && context == chatEditingContext(state: state, chatID: context.chatID) &&
            owner?.isBound(to: context) == true &&
            state.chats.contains(where: { $0.id == context.chatID && $0.form.isLive }) &&
            state.canStageAttachment(in: .chat(context.chatID), admittedUnder: fence)
    }

    func isCapturing(in state: AppState) -> Bool {
        guard case .capturing = phase else { return false }
        return isCurrent(in: state)
    }

    func canStage(in state: AppState) -> Bool {
        guard case .transferred = phase else { return false }
        return transferredFile != nil && isCurrent(in: state)
    }

    func receive(_ result: Result<ScannedDocument?, any Error>, state: AppState) {
        guard isCurrent(in: state) else {
            cancel()
            if case let .success(file?) = result, file !== transferredFile { file.discard() }
            return
        }
        guard case .capturing = phase else {
            // Repeated callbacks may contain the exact file already retained or
            // handed to staging. Do not delete that accepted file underneath it.
            if case let .success(file?) = result, file !== transferredFile {
                if case let .awaitingDismissal(.success(retained?)) = phase, retained === file { return }
                file.discard()
            }
            return
        }
        phase = .awaitingDismissal(result)
    }

    func takeAfterDismissal(state: AppState) -> Result<ScannedDocument?, any Error>? {
        guard isCurrent(in: state) else { cancel(); return nil }
        guard case let .awaitingDismissal(result) = phase else {
            if case .capturing = phase { cancel() }
            return nil // A repeated dismissal does not cancel an admitted stage.
        }
        if case let .success(file) = result { transferredFile = file }
        phase = .transferred
        return result
    }

    func cancel() {
        if case let .awaitingDismissal(.success(file)) = phase { file?.discard() }
        phase = .cancelled
    }

    deinit {
        if case let .awaitingDismissal(.success(file)) = phase { file?.discard() }
    }
}

private struct MessageComposer: View {
    @Environment(AppState.self) private var state
    let chatID: ChatLocator
    let audioNamespace: Namespace.ID
    weak var attachmentEditing: ChatAttachmentEditing?
    weak var photoEditing: MediaLibraryEditing?
    let openScheduledMessages: () -> Void
    let locationOpening: ChatLocationOpening?
    let openLocation: () -> Bool
    @State private var text = ""
    @State private var editingContext: ChatEditingBuffers.Context?
    @State private var replyPreview: Message?
    @State private var replyPreviewRead: ReplyRead?
    @State private var replyLoadFailed = false
    @State private var replyReload = 0
    @Environment(\.scenePhase) private var replyScenePhase

    private struct ReplyRead: Equatable {
        let context: ChatEditingBuffers.Context?
        let target: MessageReplyTarget?
        let loadedTarget: Message?
        let active: Bool
        let reload: Int
    }

    private var currentReplyPreview: Message? {
        let read = replyRead
        guard read.context != nil, read.target != nil else { return nil }
        if let known = read.loadedTarget { return known.canReply ? known : nil }
        guard replyPreviewRead?.context == read.context, replyPreviewRead?.target == read.target else { return nil }
        return replyPreview
    }

    private var replySelection: MessageReplyTarget? {
        guard let editingContext, editingContext == currentEditingContext else { return nil }
        return state.personalPresentation.chatEditingBuffers.reply(for: editingContext)
    }

    private var replyRead: ReplyRead {
        ReplyRead(context: currentEditingContext, target: replySelection,
            loadedTarget: (state.messages[chatID] ?? []).first { $0.id == replySelection?.messageID },
            active: replyScenePhase == .active, reload: replyReload)
    }
    private var attachment: UploadAttachment? {
        guard editingContext == currentEditingContext else { return nil }
        return attachmentEditing?.attachment(for: editingContext)
    }
    @State private var showsFileImporter = false
    @State private var scanning = false
    @State private var preparingScan = false
    @State private var scanFailure: String?
    @State private var scanAttempt: ChatDocumentScanAttempt?
    @State private var scanOperation: Task<Void, Never>?
    private var audio: AudioAttachmentRecorder? { attachmentEditing?.audio(for: currentEditingContext) }
    @State private var capture: AttachmentCapture?
    @State private var isSending = false
    @State private var showsContact = false
    @State private var sharingFence: AppState.PresentationPublicationFence?
    @State private var sharingGeneration = UUID()
    @State private var sharingContext: ChatEditingBuffers.Context?
    @State private var sharingTab: AppTab?
    @State private var sharingOperation: Task<Void, Never>?
    @State private var contactFailure = false
    @State private var sendLaterSelection: ChatSendLaterSelection?
    @State private var sendLaterNotice: String?
    @State private var scheduleAttempt: ChatScheduledTextAttempt?
    @State private var scheduleFailed = false
    @State private var scheduledAt: Date?
    @State private var scheduleTask: Task<Void, Never>?
    @State private var scheduleOperationID: UUID?
    @State private var inputFocused = false
    @State private var audioHint: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceAudioMotion

    private var captureSelection: Binding<AttachmentCapture?> {
        Binding(get: { capture }, set: {
            if $0 != nil, !beginSharing() { return }
            if $0 == .audio { beginAudio() } else { capture = $0 }
        })
    }

    private var currentEditingContext: ChatEditingBuffers.Context? {
        chatEditingContext(state: state, chatID: chatID)
    }

    private var editingText: Binding<String> {
        Binding(get: { editingContext == currentEditingContext ? text : "" }, set: updateText)
    }

    @ViewBuilder private var sendLaterControls: some View {
        if let selection = sendLaterSelection, selection.context == currentEditingContext {
            HStack {
                Button {
                    guard selection.matches(sendLaterSelection), selection.context == currentEditingContext else { return }
                    sendLaterSelection?.input = .date
                    inputFocused = true
                } label: {
                    SwiftUI.Label(selection.date.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                }
                .accessibilityLabel(localized("Send Later"))
                .accessibilityValue(selection.date.formatted(date: .abbreviated, time: .shortened))
                .accessibilityIdentifier("message-send-later-selection")
                Spacer()
                Button {
                    guard selection.matches(sendLaterSelection), selection.context == currentEditingContext else { return }
                    sendLaterSelection = nil; sendLaterNotice = nil
                } label: { Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle()) }
                .accessibilityLabel(localized("Cancel Send Later"))
                .accessibilityIdentifier("message-send-later-cancel")
            }
            .buttonStyle(.plain).foregroundStyle(.tint)
            .padding(.horizontal, 14)
            if attachment != nil || replySelection != nil {
                Text(localized("Send Later supports text only. Remove the attachment or cancel the reply first."))
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
            }
        }
        if let sendLaterNotice {
            Text(sendLaterNotice).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
                .accessibilityIdentifier("message-send-later-notice")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if audio == nil {
            if replySelection != nil {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(localized("Reply")).font(.caption.weight(.semibold))
                        if let replyPreview = currentReplyPreview {
                            Text(verbatim: messageSharingText(replyPreview, baseURL: state.connection?.baseURL) ?? replyPreview.previewText)
                                .font(.subheadline).lineLimit(2)
                        } else if replyLoadFailed, replyPreviewRead == replyRead {
                            Text(localized("Couldn’t load the original message.")).font(.subheadline).foregroundStyle(.secondary)
                            Button(localized("Try again")) { replyReload += 1 }
                        }
                    }
                    Spacer()
                    Button(localized("Cancel reply"), systemImage: "xmark.circle.fill") {
                        guard let editingContext else { return }
                        state.personalPresentation.chatEditingBuffers.selectReply(nil, for: editingContext)
                    }
                    .labelStyle(.iconOnly).accessibilityIdentifier("cancel-message-reply")
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("message-reply-selection")
            }
            if scheduleFailed, let scheduleAttempt, scheduleAttempt.context == currentEditingContext {
                VStack(alignment: .leading, spacing: 4) {
                    Text(localized("Couldn’t confirm the scheduled message.")).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: scheduleAttempt.body).font(.caption).lineLimit(2)
                    HStack {
                        Button(localized("Retry")) { submitScheduledText(scheduleAttempt) }
                            .disabled(isSending).accessibilityIdentifier("message-schedule-retry")
                        Button(localized("Scheduled messages"), action: openScheduledMessages)
                    }.font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 8)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("message-schedule-error")
            } else if let scheduledAt, editingContext != nil, editingContext == currentEditingContext {
                Button(action: openScheduledMessages) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                        Text(localized("Scheduled"))
                        Text(scheduledAt, format: .dateTime.weekday().hour().minute())
                    }.font(.caption)
                }
                .padding(.vertical, 6).accessibilityLabel(localized("Scheduled message"))
                .accessibilityValue(scheduledAt.formatted(date: .abbreviated, time: .shortened))
                .accessibilityIdentifier("message-schedule-status")
            }
            if state.isSomeoneTyping(in: chatID) {
                HStack {
                    Text(localized("Someone is typing…"))
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.72))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(localized("Someone is typing"))
                .accessibilityIdentifier("chat-typing-indicator")
            }
            if let attachment {
                HStack {
                    AttachmentDraftPreview(attachment: attachment, editingText: inputFocused) {
                        guard !isSending, let context = editingContext, context == currentEditingContext,
                              attachmentEditing?.attachment(for: context) == attachment else { return }
                        photoEditing?.edit(attachment, state: state) { [weak owner = attachmentEditing] in
                            context == currentEditingContext && owner?.attachment(for: context) == attachment
                        }
                    }
                    Spacer()
                    Button(localized("Remove attachment"), systemImage: "xmark.circle.fill") {
                        removeAttachment()
                    }
                    .labelStyle(.iconOnly)
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            if let scanFailure {
                Text(scanFailure).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.top, 8)
                    .accessibilityIdentifier("message-scan-error")
            }
            sendLaterControls
            }
            ZStack(alignment: .bottom) {
            MessageComposerBar(expanded: inputFocused && !editingText.wrappedValue.isEmpty && audio == nil,
                showsBackground: audio == nil, audioCapsule: audioNamespace,
                audioGeometryID: attachmentEditing?.audioGeometryID) {
                ZStack {
                if audio == nil {
                let attachments = Menu {
                    CameraMovieButton(capture: captureSelection)
                        .disabled(preparingScan || sendLaterSelection != nil)
                    Button {
                        _ = chooseMedia()
                    } label: {
                        SwiftUI.Label(localized("Photos"), systemImage: "photo")
                    }
                    Button(localized("Audio"), systemImage: "waveform") { beginAudio() }
                        .disabled(isSending || preparingScan || sendLaterSelection != nil || locationOpening != nil)
                        .accessibilityIdentifier("message-add-audio")
                    Button {
                        showsFileImporter = true
                    } label: {
                        SwiftUI.Label(localized("Files"), systemImage: "folder")
                    }
                    Button(localized("Scan documents"), systemImage: "doc.text.viewfinder") {
                        guard scanAttempt == nil, let context = currentEditingContext,
                              editingContext == context, let owner = attachmentEditing,
                              owner.isBound(to: context) else { return }
                        let attempt = ChatDocumentScanAttempt(context: context,
                            fence: state.presentationPublicationFence(), owner: owner)
                        guard attempt.isCurrent(in: state) else { return }
                        scanFailure = nil
                        scanAttempt = attempt
                        scanning = true
                    }
                    .disabled(!DocumentScanView.isSupported || scanAttempt != nil || preparingScan || isSending)
                    .accessibilityIdentifier("message-scan")
                    Button(localized("Contact"), systemImage: "person.crop.rectangle") {
                        guard beginSharing() else { return }
                        showsContact = true
                    }
                    .accessibilityIdentifier("message-add-contact")
                    Button(localized("Location"), systemImage: "location") {
                        guard sendLaterSelection == nil, !isSending else { return }
                        _ = openLocation()
                    }
                    .disabled(sendLaterSelection != nil || locationOpening != nil || preparingScan)
                    .accessibilityIdentifier("message-send-current-location")
                    Divider()
                    Button(localized("Send text later"), systemImage: "clock") { beginSendLater() }
                        .disabled(!canSend || scheduleAttempt != nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("message-send-later")
                    Button(localized("Scheduled messages"), systemImage: "clock.arrow.circlepath", action: openScheduledMessages)
                        .accessibilityIdentifier("message-scheduled-messages")
                    if sendLaterSelection != nil {
                        Text(localized("Cancel Send Later to send a recording or location."))
                    }
                } label: {
                    let label = SwiftUI.Label(localized("Add attachment"), systemImage: "plus")
                        .labelStyle(.iconOnly)
                    if #available(iOS 26.0, *) {
                        label
                    } else {
                        label.font(.system(size: 22))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                    }
                }
                .accessibilityIdentifier("message-add-attachment")
                .menuOrder(.fixed)
                .disabled(preparingScan || audio != nil || locationOpening != nil)
                if #available(iOS 26.0, *) {
                    attachments.buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                } else {
                    attachments.tint(.primary)
                        .background(.regularMaterial, in: Circle())
                        .overlay { Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5) }
                }
                }
                }
                .frame(width: 44, height: 44)

                ChatTextInput(text: editingText, focused: $inputFocused, editingContext: currentEditingContext,
                    editable: editingContext != nil && editingContext == currentEditingContext,
                    audioAuthoring: audio != nil,
                    showsAudioHint: audioHint != nil,
                    dateInput: sendLaterSelection,
                    dateChanged: { selection, date in
                        guard selection.matches(sendLaterSelection), selection.context == currentEditingContext,
                              sendLaterSelection?.input == .date,
                              date.timeIntervalSince1970.isFinite else { return }
                        sendLaterSelection?.date = date; sendLaterNotice = nil
                    }, textRequested: { selection in
                        guard selection.matches(sendLaterSelection), selection.context == currentEditingContext else { return }
                        sendLaterSelection?.input = .text
                    }, send: send)
                    .padding(.horizontal, 12)
                    .overlay(alignment: .leading) {
                        if audioHint != nil {
                            Text(localized("Tap and hold to record and send audio"))
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.75)
                                .padding(.horizontal, 12)
                                .allowsHitTesting(false)
                                .accessibilityIdentifier("message-audio-hint")
                                .transition(.opacity)
                        }
                    }

                HStack(spacing: 0) {
                    if audio == nil {
                    if !editingText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil {
                        Button { _ = send() } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 30))
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(localized("Send message"))
                        .accessibilityIdentifier("send-message")
                        .disabled(!isSending && !canSend)
                    } else {
                        MessageAudioShortcut(tap: showAudioHint, hold: beginAudio)
                            .disabled(editingContext == nil || editingContext != currentEditingContext || sendLaterSelection != nil)
                            .frame(width: 44, height: 44)
                    }
                    }
                }
                .frame(width: 44, height: 44)
            }
            // A real, compact UITextView stays visible to UIKit under the audio
            // capsule. Only its ink and ordinary controls are covered; hiding or
            // collapsing its native container makes UIKit drop its responder.
            .accessibilityHidden(audio != nil)
            .allowsHitTesting(audio == nil)
            if let audio, let geometryID = attachmentEditing?.audioGeometryID {
                MessageAudioRecorder(recorder: audio, capsule: audioNamespace, geometryID: geometryID,
                    reviewing: audio.isReviewing, previewPlaying: audio.isPlaying,
                    start: { attachmentEditing?.startAudio(state: state) }, close: closeAudio, send: finishAudio)
            }
            }
            .animation(reduceAudioMotion || editingContext != currentEditingContext ? nil : .smooth(duration: 0.4),
                value: audio != nil)
        }
        .background(.bar)
        .sheet(isPresented: $scanning, onDismiss: { [attempt = scanAttempt] in
            if let attempt { stageDismissedScan(attempt) }
        }) {
            if let attempt = scanAttempt {
                DocumentScanView(isCurrent: {
                    scanning && scanAttempt === attempt && attempt.isCapturing(in: state)
                }) { result in
                    attempt.receive(result, state: state)
                    if scanAttempt === attempt {
                        preparingScan = true
                        scanning = false
                    }
                }
            }
        }
        .fullScreenCover(item: $capture) { kind in
            if let context = sharingContext, let fence = sharingFence, let tab = sharingTab {
                let generation = sharingGeneration
                AttachmentCaptureSheet(kind: kind, scope: .chat(context.chatID), startsWithPhoto: true, captured: { [weak owner = attachmentEditing] attachment in
                    sharingOperation?.cancel()
                    sharingOperation = Task {
                        guard generation == sharingGeneration else {
                            await state.discardStagedAttachment(attachment, scope: .chat(context.chatID), quarantineConnection: fence.connection)
                            return
                        }
                        await sendSelectedChatAttachment(attachment, state: state, context: context,
                            fence: fence, tab: tab, owner: owner)
                    }
                }, sendOnCapture: true)
            }
        }
        .sheet(isPresented: $showsContact) {
            if let context = sharingContext, let fence = sharingFence, let tab = sharingTab {
                let generation = sharingGeneration
                MessageContactPicker(tab: tab, isCurrent: { [weak owner = attachmentEditing] in
                    generation == sharingGeneration && canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner)
                }) { [weak owner = attachmentEditing] contact in
                    showsContact = false
                    sharingOperation?.cancel()
                    sharingOperation = Task {
                        guard generation == sharingGeneration,
                              canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner) else { return }
                        do {
                            let attachment = try await SharedContact.attachment(contact, state: state)
                            guard generation == sharingGeneration else { return }
                            await sendSelectedChatAttachment(attachment, state: state, context: context,
                                fence: fence, tab: tab, owner: owner)
                        } catch {
                            if generation == sharingGeneration,
                               canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner) {
                                contactFailure = true
                            }
                        }
                    }
                }
            }
        }
        .alert(localized("Couldn’t share contact"), isPresented: $contactFailure) {
            Button(localized("OK"), role: .cancel) {}
        }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            guard attachmentEditing?.isBound(to: currentEditingContext) == true else { return }
            if chooseMedia(file: url) { return }
            importFile(url)
        }
        .task(id: replyRead) {
            let read = replyRead
            if replyPreviewRead?.context != read.context || replyPreviewRead?.target != read.target { replyPreview = nil }
            replyLoadFailed = false; replyPreviewRead = read
            if let known = read.loadedTarget { replyPreview = known.canReply ? known : nil }
            guard read.active, let target = read.target else { return }
            do {
                let message = try await state.replyTarget(chatID: chatID, target: target)
                guard !Task.isCancelled, read == replyRead else { return }
                replyPreview = message
            } catch {
                guard !Task.isCancelled, read == replyRead else { return }
                replyLoadFailed = true
            }
        }
        .task(id: audioHint) {
            guard let hint = audioHint else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard audioHint == hint else { return }
            withAnimation(.easeOut(duration: 0.2)) { audioHint = nil }
        }
        .onChange(of: replyScenePhase) { _, phase in
            if phase == .background { audioHint = nil; audio?.interruptForCall(); cancelSharing() }
        }
        .onChange(of: state.selectedTab) { _, tab in
            if let sharingTab, tab != sharingTab { cancelSharing() }
        }
        .onChange(of: replySelection) { _, target in if target != nil { inputFocused = true } }
        .onAppear { restoreEditingText() }
        .onChange(of: currentEditingContext) { audioHint = nil; cancelSharing(); clearSchedulePresentation(); cancelScan(); inputFocused = false; restoreEditingText() }
        .onChange(of: text) { _, text in if !text.isEmpty { audioHint = nil } }
        .onChange(of: state.sessionAuthorizationContextID) {
            clearSchedulePresentation()
            cancelScan()
            scanFailure = nil
        }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { clearSchedulePresentation(); cancelScan() }
        }
        .onChange(of: state.isSomeoneTyping(in: chatID)) { wasTyping, isTyping in
            guard shouldAnnounceTyping(previous: wasTyping, current: isTyping) else {
                return
            }
            AccessibilityNotification.Announcement(localized("Someone is typing")).post()
        }
        .onDisappear {
            attachmentEditing?.suspendAudio()
            replyPreview = nil; replyPreviewRead = nil; replyLoadFailed = false
            cancelScan()
            cancelScheduleObservation()
            // A native child push also disappears. Keep the same editor's
            // context, text and focus binding through that round trip rather
            // than clearing and re-admitting its native input during Back.
            // Context changes still reset through onChange above; actual entry
            // removal releases this State and its parent's attachment handle.
        }
    }

    private func beginSharing() -> Bool {
        guard let context = currentEditingContext, editingContext == context, !isSending,
              sendLaterSelection == nil, let owner = attachmentEditing else { return false }
        let fence = state.presentationPublicationFence(), tab = state.selectedTab
        guard canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner) else { return false }
        sharingGeneration = UUID(); sharingContext = context; sharingFence = fence; sharingTab = tab
        return true
    }

    private func cancelSharing() {
        sharingGeneration = UUID(); sharingContext = nil; sharingFence = nil; sharingTab = nil
        sharingOperation?.cancel(); sharingOperation = nil
        showsContact = false; capture = nil; photoEditing?.cancel()
    }

    private func chooseMedia(file: URL? = nil) -> Bool {
        guard beginSharing(), let context = sharingContext, let fence = sharingFence, let tab = sharingTab,
              let photoEditing else { return false }
        let generation = sharingGeneration
        let isCurrent: @MainActor () -> Bool = { [weak owner = attachmentEditing] in
            generation == sharingGeneration && canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner)
        }
        let receive: @MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void = { [weak owner = attachmentEditing] media, admitted in
            guard generation == sharingGeneration, admitted == fence,
                  canSendSelectedChatAttachment(state: state, context: context, fence: fence, tab: tab, owner: owner),
                  let attachment = await editedMediaAttachment(media, state: state, scope: .chat(context.chatID), fence: fence) else { return }
            guard generation == sharingGeneration else {
                await state.discardStagedAttachment(attachment, scope: .chat(context.chatID), quarantineConnection: fence.connection)
                return
            }
            await sendSelectedChatAttachment(attachment, state: state, context: context, fence: fence, tab: tab, owner: owner)
        }
        if let file { return photoEditing.selectFile(file, state: state, isCurrent: isCurrent, receive: receive) }
        photoEditing.choose(state: state, isCurrent: isCurrent, receive: receive)
        return true
    }

    private var canSend: Bool {
        audio == nil && locationOpening == nil && editingContext != nil && editingContext == currentEditingContext &&
            attachmentEditing?.isBound(to: editingContext) == true &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil) &&
            (sendLaterSelection == nil || (attachment == nil && replySelection == nil)) &&
            (replySelection == nil || currentReplyPreview?.id == replySelection?.messageID) && !isSending && !preparingScan
    }


    private func showAudioHint() {
        guard audio == nil, !isSending, !preparingScan,
              sendLaterSelection == nil, locationOpening == nil,
              editingText.wrappedValue.isEmpty, attachment == nil,
              attachmentEditing?.isBound(to: currentEditingContext) == true else { return }
        audioHint = UUID()
    }

    private func beginAudio() {
        guard audio == nil, !isSending, !preparingScan,
              sendLaterSelection == nil, locationOpening == nil,
              attachmentEditing?.isBound(to: currentEditingContext) == true,
              let opening = AudioAttachmentAdmission(state: state, scope: .chat(chatID)) else { return }
        let recorder: AudioAttachmentRecorder
        recorder = AudioAttachmentRecorder()
        // Choosing + Audio or recognizing a hold is explicit capture intent.
        // Keep the existing editor's focus; do not summon a closed keyboard.
        audioHint = nil
        if attachmentEditing?.openAudio(recorder, admission: opening, state: state) == true {
            attachmentEditing?.startAudio(state: state)
        }
    }

    private func finishAudio() { attachmentEditing?.sendAudio(state: state) }
    private func closeAudio() { attachmentEditing?.closeAudio() }

    private func cancelScan() {
        scanning = false
        scanOperation?.cancel()
        scanAttempt?.cancel()
        if scanOperation == nil { scanAttempt = nil; preparingScan = false }
        // An in-flight stage releases its file on completion. Pending sheet
        // callbacks retain their old attempt and cannot affect a replacement.
    }

    private func stageDismissedScan(_ attempt: ChatDocumentScanAttempt) {
        guard scanAttempt === attempt else { attempt.cancel(); return }
        guard let result = attempt.takeAfterDismissal(state: state) else {
            if scanOperation == nil { scanAttempt = nil; preparingScan = false }
            return
        }
        switch result {
        case .success(let file):
            guard let file else { scanAttempt = nil; preparingScan = false; return }
            preparingScan = true
            scanOperation = Task {
                defer {
                    file.discard()
                    if scanAttempt === attempt {
                        preparingScan = false; scanOperation = nil; scanAttempt = nil
                    }
                }
                guard attempt.canStage(in: state),
                      let staged = await state.prepareFileAttachment(file.url, scope: .chat(chatID)) else { return }
                guard scanAttempt === attempt, attempt.canStage(in: state) else {
                    await state.discardStagedAttachment(staged, scope: .chat(chatID),
                        quarantineConnection: attempt.fence.connection)
                    return
                }
                replaceChatEditingAttachment(staged, state: state, chatID: chatID,
                    context: attempt.context, fence: attempt.fence, owner: attachmentEditing)
            }
        case .failure(let error):
            scanFailure = error.localizedDescription
            scanAttempt = nil; preparingScan = false
        }
    }

    private func restoreEditingText() {
        editingContext = currentEditingContext
        attachmentEditing?.bind(editingContext)
        text = editingContext.map { state.personalPresentation.chatEditingBuffers.text(for: $0) } ?? ""
    }

    private func updateText(_ updatedText: String) {
        guard let editingContext, editingContext == currentEditingContext else { return }
        text = updatedText
        state.personalPresentation.chatEditingBuffers.store(updatedText, for: editingContext)
        state.composerTextChanged(updatedText, chatID: chatID)
        if !updatedText.isEmpty { scheduledAt = nil }
    }

    @discardableResult private func send() -> Bool {
        guard canSend else { return false }
        if let selection = sendLaterSelection {
            guard scheduleAttempt == nil, let context = currentEditingContext,
                  let attempt = ChatScheduledTextAttempt(selection: selection, context: context,
                    body: text, hasAttachment: attachment != nil, hasReply: replySelection != nil) else {
                sendLaterNotice = localized("Choose a future time for this text message.")
                return false
            }
            sendLaterSelection = nil; sendLaterNotice = nil
            updateText("")
            scheduleAttempt = attempt
            submitScheduledText(attempt)
            return true
        }
        let submitted = text
        let submittedContext = editingContext
        let fence = state.presentationPublicationFence()
        let submittedAttachments = editingContext.flatMap { attachmentEditing?.take(for: $0) }.map { [$0] } ?? []
        let submittedReply = replySelection
        if let editingContext { state.personalPresentation.chatEditingBuffers.selectReply(nil, for: editingContext) }
        updateText("")
        isSending = true
        Task {
            var admitted = false
            if state.canPublishPresentation(fence) {
                await state.sendMessage(body: submitted, attachments: submittedAttachments, chatID: chatID, replyTo: submittedReply,
                    onAdmitted: { admitted = true; isSending = false })
            }
            if !admitted {
                isSending = false
                if let submittedContext, editingContext == submittedContext, currentEditingContext == submittedContext,
                   state.canPublishPresentation(fence), !state.isChatUnavailable(chatID) {
                    if text.isEmpty { updateText(submitted) }
                    if let submittedReply {
                        state.personalPresentation.chatEditingBuffers.selectReply(submittedReply, for: submittedContext)
                    }
                    if let attachment = submittedAttachments.first, attachmentEditing?.attachment(for: submittedContext) == nil {
                        _ = attachmentEditing?.replace(attachment, for: submittedContext) { value in
                            await state.discardStagedAttachment(value, scope: .chat(chatID), quarantineConnection: fence.connection)
                        }
                    } else if let attachment = submittedAttachments.first {
                        await state.discardStagedAttachment(attachment, scope: .chat(chatID), quarantineConnection: fence.connection)
                    }
                } else {
                    for attachment in submittedAttachments {
                        await state.discardStagedAttachment(attachment, scope: .chat(chatID), quarantineConnection: fence.connection)
                    }
                }
            }
        }
        return true
    }


    private func submitScheduledText(_ attempt: ChatScheduledTextAttempt) {
        guard !isSending, scheduleAttempt == attempt, attempt.context == currentEditingContext,
              editingContext == attempt.context else { return }
        let operation = UUID()
        scheduleOperationID = operation
        isSending = true
        scheduleFailed = false
        scheduleTask = Task {
            defer {
                if scheduleOperationID == operation { isSending = false; scheduleTask = nil; scheduleOperationID = nil }
            }
            guard scheduleOperationID == operation, scheduleAttempt == attempt,
                  attempt.context == currentEditingContext, !Task.isCancelled else { return }
            do {
                let batch = try await state.scheduleChatMessage(chatID: chatID, id: attempt.id,
                    body: attempt.body, sendAt: attempt.sendAt)
                guard scheduleOperationID == operation, scheduleAttempt == attempt,
                      attempt.context == currentEditingContext, !Task.isCancelled else { return }
                if batch.cancelledAt == nil, batch.pausedAt == nil, batch.completedAt == nil {
                    scheduledAt = text.isEmpty ? batch.sendAt : nil
                } else {
                    scheduledAt = nil
                    sendLaterNotice = localized("This schedule already has a result. Open Scheduled messages to check it.")
                }
                scheduleAttempt = nil
            } catch {
                guard scheduleOperationID == operation, scheduleAttempt == attempt,
                      attempt.context == currentEditingContext, !Task.isCancelled else { return }
                scheduleFailed = true
            }
        }
    }

    private func beginSendLater() {
        guard canSend, scheduleAttempt == nil, let context = currentEditingContext else { return }
        guard attachment == nil, replySelection == nil else {
            sendLaterNotice = localized("Send Later supports text only. Remove the attachment or cancel the reply first.")
            return
        }
        if let selection = sendLaterSelection, selection.context == context { sendLaterSelection?.input = .date }
        else {
            sendLaterSelection = ChatSendLaterSelection(id: UUID(), context: context,
                date: EmailSendLaterTime.suggestions(after: Date()).last ?? Date().addingTimeInterval(3600))
        }
        sendLaterNotice = nil
        inputFocused = true
    }

    private func cancelScheduleObservation() {
        guard scheduleOperationID != nil else { return }
        scheduleOperationID = nil
        scheduleTask?.cancel(); scheduleTask = nil
        isSending = false
        scheduleFailed = scheduleAttempt?.context == currentEditingContext && scheduleAttempt != nil
        // Observation cancellation never cancels the server batch. Only the
        // exact immutable attempt can be retried; the server list remains truth.
    }

    private func clearSchedulePresentation() {
        cancelScheduleObservation()
        sendLaterSelection = nil; sendLaterNotice = nil
        scheduleAttempt = nil; scheduleFailed = false; scheduledAt = nil
    }

    private func importFile(_ url: URL) {
        guard let context = currentEditingContext, attachmentEditing?.isBound(to: context) == true else { return }
        let fence = state.presentationPublicationFence()
        let state = state, chatID = chatID
        Task { [weak attachmentEditing] in
            guard state.canStageAttachment(in: .chat(chatID), admittedUnder: fence),
                  let staged = await state.prepareFileAttachment(url, scope: .chat(chatID)) else { return }
            guard !Task.isCancelled, state.canStageAttachment(in: .chat(chatID), admittedUnder: fence),
                  attachmentEditing?.replace(staged, for: context, discard: { attachment in
                      await state.discardStagedAttachment(attachment, scope: .chat(chatID),
                          quarantineConnection: fence.connection)
                  }) == true else {
                await state.discardStagedAttachment(staged, scope: .chat(chatID),
                    quarantineConnection: fence.connection)
                return
            }
        }
    }

    private func replaceMediaAttachment(_ replacement: UploadAttachment) {
        replaceChatEditingAttachment(replacement, state: state, chatID: chatID,
            context: currentEditingContext, fence: state.presentationPublicationFence(), owner: attachmentEditing)
    }

    private func removeAttachment() {
        guard let editingContext else { return }
        attachmentEditing?.remove(for: editingContext)
    }
}
