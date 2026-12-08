import SwiftUI

// Original Messages has no primary tabs. Its bottom toolbar is occluded by
// Basstok's TabView (observed on iOS 27); use the native navigation Search
// drawer and top Compose so both actions and all primary tabs remain usable.
private struct MessagesSearch: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let enabled: Bool

    func body(content: Content) -> some View {
        content.background(NativeSearchListContainment(enabled: enabled,
            search: .init(text: $text, isPresented: $isPresented)).frame(width: 0, height: 0))
    }
}

// The compact stack can mount its Folders root and Inbox child together.
enum MessagesCompactReadOwner: Equatable { case parent, child, returningToChild }

// Account metadata may arrive after restored admission. It isn't a new Inbox
// query or authorization and must not restart an admitted personal Inbox GET.
struct MessagesListReadIdentity: Equatable {
    let scope: PersonalPresentation.Scope
    let active: Bool
    let folder: MessagesFolder
    let query: String
    let connectionsRevision: Int
    let personalInbox: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.active == rhs.active && lhs.folder == rhs.folder && lhs.query == rhs.query &&
            lhs.connectionsRevision == rhs.connectionsRevision && lhs.personalInbox == rhs.personalInbox &&
            (lhs.personalInbox ? lhs.scope.matchesAccountRead(rhs.scope) : lhs.scope == rhs.scope)
    }
}

private struct PrivateMessagesInboxRead: Equatable {
    let scope: PersonalPresentation.Scope
    let active: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.active == rhs.active && lhs.scope.matchesAccountRead(rhs.scope)
    }
}

extension EnvironmentValues {
    @Entry var isNewMessagePresented = false
}




struct MessagesRootList: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isNewMessagePresented) private var isNewMessagePresented
    let originatingTab: AppTab
    let newMessage: () -> Void
    let open: (ChatDestination) -> Void
    var openPrivate: ((PrivateMessagingInboxRow) -> Void)? = nil
    var selectedPrivate: String? = nil
    var openGroup: ((PrivateMessagesGroupDestination) -> Void)? = nil
    var selectedGroup: PrivateMessagingRoomLocator? = nil
    var selectedChat: ChatLocator?
    var inboxDefaultChanged: ((ChatLocator?) -> Void)? = nil
    var openFolder: ((MessagesFolder) -> Void)?
    var openCollection: (PostsCollectionDestination) -> Void = { _ in }
    var collectedPosts: TodayPresentation? = nil
    var openWebsite: (WebsiteReaderEntryRoute) -> Void = { _ in }
    let websiteEntryScope: PersonalPresentation.Scope?
    let connectWebsite: () -> Void
    let createGroup: () -> Void
    var websiteLinksChanged: (([LinkedWebsite]) -> Void)? = nil
    var websiteReaders: [String: WebsiteReaderOwner] = [:]
    var retainWebsiteReader: ((WebsiteReaderOwner) -> Void)? = nil
    var compactReadOwner: (() -> MessagesCompactReadOwner)? = nil
    @State private var localModel = MessagesFilingPresentation()
    private var usesPersonalFollowingModel: Bool { isCommunities && !state.isCommunityContext }
    private var isPersonalMessages: Bool { originatingTab == .messages && !state.isCommunityContext }
    private var usesPersonalInbox: Bool { isPersonalMessages && folder == .inbox && search.isEmpty }
    private var model: MessagesFilingPresentation {
        if usesPersonalFollowingModel { return state.followingPresentation }
        if usesPersonalInbox { return state.personalPresentation.messagesInbox }
        return localModel
    }
    @State private var history = MessageHistorySearch()
    @State private var folder = MessagesFolder.inbox
    @State private var search = ""
    @State private var searchPresented = false
    @State private var editMode = EditMode.inactive
    @State private var selection: Set<MessagesEntryTarget> = []
    @State private var deleting: Set<MessagesEntryTarget> = []
    private struct PermanentDeletionSelection {
        let target: MessagesEntryTarget
        let owner: MemberIdentity
        let scope: PersonalPresentation.Scope
        let fence: AppState.PresentationPublicationFence
    }
    @State private var permanentlyDeleting: PermanentDeletionSelection?
    @State private var website: LinkedWebsite?
    @State private var websiteScope: PersonalPresentation.Scope?
    @State private var readTask: Task<Void, Never>?
    @State private var readFailed = false
    @State private var folderMenu = MessagesFolderMenuState()
    @State private var replacement: PrivateMessagingWire.OwnDevice?
    @State private var historySettings: PrivateMessagesHistoryDestination?
    @State private var historyConsent: HistoryConsent?
    @State private var showsHistoryConsent = false
    private struct HistoryConsent {
        let destination: PrivateMessagesHistoryDestination
        let selection: PrivateMessagingRecovery.Head
    }
    private var privateInbox: PrivateMessagingInbox { state.personalPresentation.privateMessageInbox }
    private var showsPrivateInbox: Bool {
        openPrivate != nil && isPersonalMessages && folder == .inbox && privateInbox.isCurrent(in: state)
    }
    private var privateRows: [PrivateMessagingInboxRow] {
        if search.isEmpty { return privateInbox.rows }
        return privateInbox.rows.filter { $0.peer.displayName?.localizedCaseInsensitiveContains(search) == true }
    }
    private var privateRooms: [PrivateMessagingRoom] {
        guard openGroup != nil && privateInbox.roomsSupported else { return [] }
        if search.isEmpty { return privateInbox.rooms }
        return privateInbox.rooms.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }
    private var privateInboxActive: Bool {
        // The sheet keeps its Inbox mounted. Its encrypted read resumes when
        // the person returns, after any work in that New Message conversation.
        openPrivate != nil && usesPersonalInbox && readIdentity.active && scenePhase == .active && !isNewMessagePresented
    }
    private var showsHistorySettings: Bool {
        showsPrivateInbox && usesPersonalInbox && !searchPresented && !editMode.isEditing && privateInbox.recoverySupported
    }
    private var hasPrivateInboxContent: Bool {
        guard showsPrivateInbox else { return false }
        if !privateRows.isEmpty || privateInbox.next != nil || privateInbox.listFailed ||
            !privateRooms.isEmpty || privateInbox.roomNext != nil || privateInbox.roomFailed { return true }
        switch privateInbox.setup {
        case .existing, .failed, .credentialUnconfirmed: return true
        default: return false
        }
    }
    private struct FolderReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let active: Bool
    }
    private var folderReadIdentity: FolderReadIdentity {
        .init(scope: state.personalPresentationScope,
            active: !usesFoldersParent && folder == .inbox && isCurrentList && (hasSuccessfulRead || hasCurrentFailure) && !model.busy)
    }
    private var showsFolderMenu: Bool {
        folderMenu.isVisible(selected: folder, scope: state.personalPresentationScope, showUnavailable: !isCommunities)
    }
    private var personalCompactReadOwner: MessagesCompactReadOwner? {
        isPersonalMessages && usesFoldersParent ? compactReadOwner?() : nil
    }
    private var parentReadIdentity: MessagesListReadIdentity {
        let owner = personalCompactReadOwner
        return .init(scope: state.personalPresentationScope,
            active: owner.map { $0 == .parent && isCurrentList } ?? true,
            folder: .inbox, query: "", connectionsRevision: owner == nil ? 0 : state.websiteConnectionsRevision,
            personalInbox: owner != nil)
    }
    private var readIdentity: MessagesListReadIdentity {
        .init(scope: state.personalPresentationScope,
            active: isCurrentList && (personalCompactReadOwner == nil || personalCompactReadOwner == .child),
            folder: folder, query: search, connectionsRevision: state.websiteConnectionsRevision,
            personalInbox: usesPersonalInbox)
    }
    private struct SourceInventoryIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let active: Bool
        let revision: Int
    }
    private var sourceInventoryIdentity: SourceInventoryIdentity {
        .init(scope: state.personalPresentationScope, active: originatingTab == .messages && isCurrentList,
            revision: state.websiteConnectionsRevision)
    }
    private var rows: [MessagesRootEntry] {
        guard model.matchesQuery(folder: folder, query: search) else { return [] }
        return model.items(in: state, retainingCommunityTab: isCommunities)
    }
    private var hasSuccessfulRead: Bool {
        model.matchesQuery(folder: folder, query: search) && model.hasSuccessfulRead(in: state)
    }
    private var hasCurrentFailure: Bool {
        model.hasFailure(in: state, folder: folder, query: search, retainingCommunityTab: isCommunities)
    }
    private var listRows: [MessagesRootEntry] { rows }
    private var firstInboxChat: ChatLocator? {
        guard inboxDefaultChanged != nil, isCurrentList, folder == .inbox, search.isEmpty else { return nil }
        return rows.lazy.compactMap(\.chat).first?.id
    }
    private var canEditEntries: Bool {
        // This toolbar belongs to the list destination, not its Folders parent.
        // Parent appearance callbacks can overlap the native push transition;
        // selection availability follows the rows already on screen.
        !listRows.isEmpty
    }
    private var isCurrentList: Bool {
        state.selectedTab == originatingTab && MessagesFilingPresentation.allowed(state)
    }
    private var isCommunities: Bool { originatingTab == .communities }
    // The split view's sidebar can itself be compact. Only its parent knows
    // whether selecting a folder pushes a screen or filters this list.
    private var usesFoldersParent: Bool { openFolder != nil }
    private var title: String {
        if folder != .inbox { return folder.title }
        if isCommunities { return localized("Following") }
        if usesFoldersParent { return localized("Inbox") }
        return localized(originatingTab == .communityMessages ? "Direct messages" : "Messages")
    }
    private var filingAction: NativeFilingPresentation { folder == .inbox ? .archive : .returnTo(localized(isCommunities ? "Following" : "Inbox")) }
    private var ownSiteTitle: String {
        personalSiteTitle(state.connection?.account, in: state)
    }
    private var sourceInboxResolved: Bool {
        !LinkedWebsiteAvailability.enabled || originatingTab != .messages || folder != .inbox ||
            model.hasResolvedSources(in: state)
    }
    private var showsEmptyInbox: Bool {
        // A real Chat remains an entry before its first Message.
        folder == .inbox && search.isEmpty && isCurrentList &&
            hasSuccessfulRead && sourceInboxResolved && !model.discardedEarlier && !model.hasMore &&
            rows.isEmpty
    }
    private var emptyCollection: some View {
        EmptyCollectionView(title: folder == .inbox ? (isCommunities ? "No channels yet" : "No messages yet") : folder == .archive ? "No archived entries" : "No deleted entries",
            systemImage: folder == .inbox ? (isCommunities ? "text.rectangle" : "bubble.left.and.bubble.right") : folder.symbol,
            actionTitle: folder == .inbox && !isCommunities ? "New Message" : nil,
            actionIdentifier: isCommunities ? "empty-communities-join" : "empty-messages-compose",
            action: newMessage)
    }

    var body: some View {
        Group {
            if usesFoldersParent {
                foldersList
                    .navigationDestination(for: MessagesFolder.self) { destination in
                        messageList.listStyle(.plain)
                            .id(state.messagesNavigationRevision)
                            .onChange(of: destination, initial: true) { _, destination in
                                folder = destination
                                search = ""; searchPresented = false
                            }
                    }
            } else if isCommunities { messageList.listStyle(.insetGrouped) }
            else { messageList.listStyle(.plain) }
        }
        .task(id: folderReadIdentity) { await loadFolderChoices() }
        .task(id: sourceInventoryIdentity) {
            if sourceInventoryIdentity.active { try? await state.refreshConnectedWebsites() }
        }
        .onChange(of: state.personalPresentationScope) { previous, current in
            if usesPersonalInbox, previous.matchesAccountRead(current) { return }
            reset()
        }
        .onChange(of: state.accountPresentationUnavailable) { if state.accountPresentationUnavailable { reset() } }
        .onChange(of: state.messagesNavigationRevision) {
            guard originatingTab == .messages, state.selectedTab == .messages else { return }
            folder = .inbox; search = ""; searchPresented = false; selection = []; editMode = .inactive
            deleting = []; permanentlyDeleting = nil
            historySettings = nil
            historyConsent = nil
            showsHistoryConsent = false
        }
        .onChange(of: state.postsNavigationRevision) {
            guard isCommunities, state.selectedTab.primaryDestination == .communities else { return }
            search = ""; searchPresented = false
        }
    }

    private var foldersList: some View {
        List {
            Section {
                ForEach(MessagesFolder.allCases) { destination in
                    // A folder choice selects one destination from the parent.
                    // The existing path owner replaces its folder prefix, so a
                    // repeated visit cannot append Inbox above another Inbox.
                    Button { folder = destination; search = ""; searchPresented = false; openFolder?(destination) } label: {
                        HStack {
                            SwiftUI.Label {
                                Text(destination == .inbox ? "Inbox" : destination.title)
                                    .foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: destination.symbol)
                                    .foregroundStyle(.tint)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(editMode.isEditing)
                    .id(destination)
                    .accessibilityIdentifier("messages-folder-" + destination.rawValue)
                }
            }
            if LinkedWebsiteAvailability.enabled, originatingTab == .messages {
                Section {
                    ForEach(state.connectedWebsites.filter { $0.read_mode == .server && $0.hasVerifiedWebsiteIdentity }) { link in
                        NavigationLink {
                            MessagesSourceInboxDestination(link: link)
                        } label: {
                            SwiftUI.Label(link.signedInLabel, systemImage: "bubble.left.and.bubble.right")
                        }.accessibilityIdentifier("messages-source-inbox-" + link.id)
                    }
                }
            }
            if hasCurrentFailure {
                Section {
                    Text("Couldn’t update Messages.").font(.footnote).foregroundStyle(.secondary)
                    if model.hasMutationRetry { Button("Try again") { model.retryMutation(state: state) }.allowsHitTesting(!model.busy) }
                    Button("Refresh") { Task { await load() } }.allowsHitTesting(!model.busy)
                }
            }
        }
        .resetParentListScroll()
        .listStyle(.insetGrouped)
        .navigationTitle(localized("Folders"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Message", systemImage: "square.and.pencil", action: newMessage)
                    .accessibilityIdentifier("new-message")
            }
        }
        .task(id: parentReadIdentity) {
            // A hidden Folders parent is not the initial Inbox read owner.
            // Nor is the temporary parent reveal during repeat-tab return.
            guard parentReadIdentity.active else { return }
            folder = .inbox; search = ""; searchPresented = false
            selection = []; editMode = .inactive
            model.suspendReads()
            await refresh(explicitlyRequested: false)
        }
        .onChange(of: editMode) { if !editMode.isEditing { selection = [] } }
        .onChange(of: state.selectedTab) {
            if !isCurrentList { suspendReads(); selection = []; editMode = .inactive }
        }
        .onDisappear { selection = []; editMode = .inactive }
        .refreshable { await refresh() }
    }

    private var messageList: some View {
        List(selection: $selection) {
            if showsHistorySettings, !privateRows.isEmpty, let offer = privateInbox.recoveryOffer {
                Section {
                    Button(localized("Turn on backup"), systemImage: "clock.arrow.circlepath") {
                        let destination = PrivateMessagesHistoryDestination(scope: state.personalPresentationScope,
                            fence: state.presentationPublicationFence())
                        historyConsent = .init(destination: destination, selection: offer)
                        showsHistoryConsent = true
                    }.accessibilityIdentifier("messages-history-offer")
                }
            }
            if showsPrivateInbox && !editMode.isEditing { encryptedInboxRows }
            if isCommunities, folder == .inbox, search.isEmpty {
                Section {
                    collectionRow(.all) {
                        SwiftUI.Label {
                            Text("Today")
                        } icon: { Image(systemName: "newspaper").foregroundStyle(.primary) }
                    }.id(PostsCollectionDestination.all).accessibilityIdentifier("all-posts")
                }
                Section {
                    if let collectedPosts {
                        // Use the same
                        // owned Posts path as the other Browse destinations.
                        collectionRow(.official) {
                            SwiftUI.Label {
                                Text(OfficialPostsSource.displayName)
                            } icon: { BasstokBrandAvatar(size: 24) }
                        }
                        .contextMenu {
                            Button(collectedPosts.officialFollowing == true ? "Unfollow Basstok Inc." : "Follow Basstok Inc.",
                                   systemImage: collectedPosts.officialFollowing == true ? "minus.circle" : "plus.circle") {
                                Task { await collectedPosts.setOfficialFollowing(collectedPosts.officialFollowing != true, state: state) }
                            }
                            .disabled(collectedPosts.officialFollowing == nil || collectedPosts.changingOfficialFollow)
                            .accessibilityIdentifier("official-posts-follow")
                        }
                        .accessibilityIdentifier("official-posts-source")
                        .task(id: state.personalPresentationScope) {
                            if collectedPosts.officialFollowing == nil { await collectedPosts.load(state: state) }
                        }
                    }
                    savedEntryRows
                    if !state.isCommunityContext, state.connection?.account != nil {
                        collectionRow(.home) {
                            SwiftUI.Label {
                                Text(verbatim: selfIdentityLabel(name: ownSiteTitle))
                            } icon: { Image(systemName: "house").foregroundStyle(.primary) }
                        }.accessibilityIdentifier("your-home")
                    }
                } header: {
                    Text("Channels").font(.headline).foregroundStyle(.secondary).textCase(nil)
                }
            }
            if isCommunities {
                if !listRows.isEmpty && (folder != .inbox || !search.isEmpty) { Section { savedEntryRows } }
            } else { savedEntryRows }
            if showsEmptyInbox && !listRows.isEmpty && !isCommunities {
                emptyCollection
                    .listRowSeparator(.hidden)
            }
            if hasCurrentFailure && (isCommunities || hasSuccessfulRead || model.nextCursor != nil || model.hasMutationRetry) {
                Section {
                    Text(isCommunities ? "Couldn’t update Posts." : "Couldn’t update Messages.").font(.footnote).foregroundStyle(.secondary)
                    if model.hasMutationRetry { Button("Try again") { model.retryMutation(state: state) }.allowsHitTesting(!model.busy) }
                    Button("Refresh") { Task { await load() } }.allowsHitTesting(!model.busy)
                }.accessibilityIdentifier("messages-filing-error")
            }
            if LinkedWebsiteAvailability.enabled, !isCommunities, folder == .inbox {
                if model.sourceFailureVisible {
                    Section {
                        Text("Couldn’t check some connected conversations.").font(.footnote).foregroundStyle(.secondary)
                        Button("Try again") {
                            Task {
                                await model.loadSources(state: state, folder: folder, query: search,
                                    retry: model.sourceFailed ? nil : model.sourceFailures.first)
                            }
                        }.allowsHitTesting(!model.sourceBusy)
                    }.accessibilityIdentifier("messages-source-error")
                }
                if model.hasMoreSources {
                    Button("Load more conversations") { Task { await model.loadSources(state: state, folder: folder, query: search, more: true) } }
                        .disabled(editMode.isEditing).allowsHitTesting(!model.sourceBusy)
                        .accessibilityIdentifier("messages-source-more")
                }
            }
            if model.hasMore {
                Button("Load more") { Task { await load(more: true) } }
                    .disabled(editMode.isEditing).allowsHitTesting(!model.busy).accessibilityIdentifier("messages-filing-more")
            }
            if model.discardedEarlier {
                Button("Back to start") { Task { await load() } }.disabled(editMode.isEditing).allowsHitTesting(!model.busy)
            }
            if readFailed { Text("Couldn’t mark messages as read. Try again.").font(.footnote).foregroundStyle(.secondary) }
            if !isCommunities && !search.isEmpty && !editMode.isEditing {
                Section("Message history") {
                    ForEach(history.hits(in: .init(state: state)).filter { !state.isChatUnavailable($0.id.chatID) }) { hit in
                        Button { open(hit.id) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(searchChatTitle(hit.id.chatID)).font(.headline)
                                Text(verbatim: hit.excerpt).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("message-search-" + hit.messageID)
                    }
                    if history.failed { Button("Try again") { Task { await history.load(state: state, query: search) } } }
                    else if let cursor = history.nextCursor {
                        Button("Load more messages") { Task { await history.load(state: state, query: search, cursor: cursor) } }
                            .allowsHitTesting(!history.busy)
                    }
                }
            }
        }
        // Reset only the native List identity offscreen; the navigation title
        // and toolbar remain owned by the stable destination.
        .resetParentListScroll(enabled: isCommunities, keepsContentMounted: true)
        .background {
            if isCommunities { NativeSearchListContainment(enabled: true) }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .toolbar(editMode.isEditing ? .hidden : .automatic, for: .tabBar)
        // Browse selects a site; Search belongs to that site's content list.
        .modifier(MessagesSearch(text: $search, isPresented: $searchPresented,
            enabled: !isCommunities && (!listRows.isEmpty || !privateRows.isEmpty || model.hasMore || !search.isEmpty || searchPresented)))
        .overlay {
            if listRows.isEmpty && !hasPrivateInboxContent && search.isEmpty && (!isCommunities || folder != .inbox) {
                if !MessagesFilingPresentation.canRetain(state) {
                    ContentUnavailableView(isCommunities ? "Posts unavailable" : "Messages unavailable", systemImage: "exclamationmark.bubble")
                } else if !readIdentity.active { Color.clear }
                else if !hasSuccessfulRead && !hasCurrentFailure {
                    if originatingTab == .messages {
                        ProgressView().accessibilityIdentifier("messages-loading")
                    } else {
                        ContentUnavailableView {
                            SwiftUI.Label(title, systemImage: isCommunities ? "newspaper" : "bubble.left.and.bubble.right")
                        } actions: {
                            if !isCommunities { Button("New Message", action: newMessage) }
                        }
                    }
                }
                else if hasCurrentFailure && !hasSuccessfulRead {
                    ContentUnavailableView { SwiftUI.Label(isCommunities ? "Posts unavailable" : "Messages unavailable", systemImage: "exclamationmark.bubble") }
                        description: { Text("Try again in a moment.") }
                        actions: { Button("Try again") { Task { await load() } } }
                } else if hasSuccessfulRead && !model.discardedEarlier && !model.hasMore && sourceInboxResolved {
                    emptyCollection
                } else if originatingTab == .messages && !hasCurrentFailure && !model.sourceFailureVisible && !model.hasMore && !model.hasMoreSources {
                    ProgressView().accessibilityIdentifier("messages-loading")
                }
            }
        }
        .toolbar {
            if editMode.isEditing {
                ToolbarItemGroup(placement: .bottomBar) { selectionActions }
            }
        }
        .toolbar {
            if isCommunities, folder == .inbox, search.isEmpty {
                NewsPageTitle(subtitle: localized("Following"))
            }
            if !usesFoldersParent, showsFolderMenu {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Folders", selection: $folder) {
                            ForEach(MessagesFolder.allCases) { SwiftUI.Label($0 == .inbox ? (isCommunities ? "Following" : "Inbox") : $0.title, systemImage: $0.symbol).tag($0) }
                        }
                    } label: { SwiftUI.Label("Folders", systemImage: "tray") }
                    .accessibilityIdentifier("messages-folders")
                }
            }
            if editMode.isEditing || (isCurrentList && canEditEntries) {
                NativeFilingSelectionButton(editMode: $editMode, accessibilityIdentifier: "edit-messages")
            }
            if showsHistorySettings {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Messages history"), systemImage: "clock.arrow.circlepath", action: openHistorySettings)
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("messages-history-settings")
                }
            }
            if !editMode.isEditing && !isCommunities {
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("New Message", action: newMessage)
                        if !usesFoldersParent && originatingTab == .messages {
                            ForEach(state.connectedWebsites.filter { $0.read_mode == .server && $0.hasVerifiedWebsiteIdentity }) { link in
                                NavigationLink(link.signedInLabel) { MessagesSourceInboxDestination(link: link) }
                            }
                        }
                        if state.canImportPrivateChatHistory {
                            Button("Import WhatsApp chat", systemImage: "square.and.arrow.down") { state.beginPrivateChatImport() }
                                .accessibilityIdentifier("import-whatsapp-chat")
                        }
                    } label: { SwiftUI.Label("New Message", systemImage: "square.and.pencil") } primaryAction: { newMessage() }
                    .keyboardShortcut("n", modifiers: .command).accessibilityIdentifier("new-message")
                }
            }
        }
        .environment(\.editMode, $editMode)
        .sheet(item: $historySettings) { destination in
            PrivateMessagesHistorySettings(destination: destination)
        }
        .modifier(PrivateMessagesBackupConsent(isPresented: $showsHistoryConsent, selection: historyConsent?.selection,
            deferred: true) { expected, enabled in
            guard let consent = historyConsent, expected.sameSelection(as: consent.selection),
                  consent.destination.permits(state), showsHistorySettings, scenePhase == .active else { return }
            historyConsent = nil
            Task {
                guard consent.destination.permits(state) else { return }
                do {
                    try await state.setAutomaticPrivateMessagingRecovery(enablingAt: enabled ? consent.selection : nil)
                } catch {
                    if consent.destination.permits(state) { historySettings = consent.destination }
                }
            }
        })
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { historyConsent = nil; showsHistoryConsent = false }
        }
        .confirmationDialog(isCommunities ? "Delete from Posts?" : "Delete from Messages?", isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } }), titleVisibility: .visible) {
            Button(isCommunities ? "Delete from Posts" : "Delete from Messages", role: .destructive) { file(deleting, into: .trash); deleting = [] }
            Button("Cancel", role: .cancel) { deleting = [] }
        } message: {
            Text("Only these entries move to Deleted. Communications, website access and community memberships stay unchanged. You can restore entries later.")
        }
        .confirmationDialog("Delete conversation permanently?", isPresented: Binding(
            get: { permanentlyDeleting != nil }, set: { if !$0 { permanentlyDeleting = nil } }), titleVisibility: .visible) {
            Button("Delete Permanently", role: .destructive) {
                guard let pending = permanentlyDeleting else { return }
                permanentlyDeleting = nil
                guard pending.owner == state.currentMemberIdentity, pending.scope == state.personalPresentationScope,
                      state.canPublishPresentation(pending.fence), folder == .trash else { return }
                model.permanentlyDelete(pending.target, state: state)
                selection = []; editMode = .inactive
            }
            Button("Cancel", role: .cancel) { permanentlyDeleting = nil }
        } message: {
            Text("This conversation and its attachments will be permanently deleted for you. Other people keep their copies.")
        }
        .onChange(of: model.completedPermanentDeletion) { _, completed in
            guard let completed, completed.owner == state.currentMemberIdentity,
                  isCurrentList else { return }
            let fence = state.presentationPublicationFence()
            Task {
                guard completed.owner == state.currentMemberIdentity, state.canPublishPresentation(fence) else { return }
                await load()
            }
        }
        .navigationDestination(item: $website) {
            if let scope = websiteScope, scope == state.personalPresentationScope, isCurrentList {
                LinkedWebsiteReaderView(link: $0, initialURL: $0.base_url,
                    admittedScope: scope, startInManagement: true,
                    owner: websiteReaders[$0.id] ?? state.websiteReaders[$0.id],
                    retainOwner: retainWebsiteReader ?? state.retainWebsiteReader)
            }
        }
        .task(id: readIdentity) {
            guard readIdentity.active else { return }
            selection = []; editMode = .inactive
            // Retire the previous view's read before this task takes ownership.
            // Its cancellation handler still cancels only its captured task.
            if usesFoldersParent { model.suspendReads() }
            await refresh(explicitlyRequested: false)
        }
        .task(id: PrivateMessagesInboxRead(scope: state.personalPresentationScope, active: privateInboxActive)) {
            guard !Task.isCancelled else { return }
            if privateInboxActive { await privateInbox.load(state) }
            else if usesPersonalInbox, openPrivate != nil { privateInbox.suspend() }
        }
        .task(id: MessageSearchTaskIdentityForRoot(scope: .init(state: state), query: search, active: isCurrentList && !isCommunities)) {
            if isCurrentList && !isCommunities { await history.load(state: state, query: search) }
            else { history.cancel() }
        }
        .refreshable {
            for reader in websiteReaders.values { reader.refreshIdentity() }
            await refresh()
            if privateInboxActive { await privateInbox.load(state) }
        }
        .confirmationDialog(localized("Replace your Messages device?"), isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), titleVisibility: .visible, presenting: replacement) { device in
            Button(localized("Replace device"), role: .destructive) {
                replacement = nil
                guard showsPrivateInbox else { return }
                Task { await privateInbox.load(state, replacing: device) }
            }
            Button(localized("Cancel"), role: .cancel) { replacement = nil }
        } message: { device in
            Text(verbatim: localized("New messages will arrive here. Older messages stay on the previous device.\n{0}",
                PrivateMessagingBundle.fingerprint(device.key)))
        }
        .onChange(of: websiteEntryScope) { previous, current in
            guard current == nil, let previous else { return }
            Task {
                await model.websiteEntryDismissed(admittedUnder: previous, state: state,
                    folder: folder, query: search)
            }
        }
        .onChange(of: search) {
            var bounded = String(search.prefix(256))
            while bounded.utf8.count > 256 { bounded.removeLast() }
            if search != bounded { search = bounded }
        }
        .onChange(of: editMode) { if !editMode.isEditing { selection = [] } }
        .onChange(of: firstInboxChat, initial: true) { _, first in inboxDefaultChanged?(first) }
        .onChange(of: website) { if website == nil { websiteScope = nil } }
        .onChange(of: state.selectedTab) {
            if !isCurrentList {
                suspendReads()
                selection = []; editMode = .inactive; deleting = []; permanentlyDeleting = nil
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active, readIdentity.active { Task { await refresh(explicitlyRequested: false) } }
            else if scenePhase == .background { suspendReads() }
        }
        .onDisappear {
            // Connection management may disconnect or replace its source. Keep
            // its existing re-admission boundary; ordinary browsing only suspends.
            if website != nil, websiteScope == state.personalPresentationScope {
                reset(preservingWebsite: true)
            } else if MessagesFilingPresentation.canRetain(state) {
                // Native Folders/Inbox transitions share this model. The old
                // view must not cancel a read already started by its successor.
                if usesFoldersParent { history.cancel(); readTask?.cancel(); readTask = nil }
                else { suspendReads() }
            }
            else { reset() }
        }
    }

    @ViewBuilder private var encryptedInboxRows: some View {
        if search.isEmpty && privateInbox.discardedNewer {
            Button(localized("Back to start")) { Task { await privateInbox.load(state) } }
                .disabled(privateInbox.busy)
        }
        ForEach(privateRows) { row in
            let name = row.peer.displayName ?? localized("Private message")
            Button {
                guard showsPrivateInbox, privateInbox.rows.contains(row) else { return }
                openPrivate?(row)
            } label: {
                ConversationRowLayout(title: name, date: nil, showsDisclosure: selectedPrivate == nil,
                    selected: selectedPrivate == row.id, attribution: nil) {
                    MemberAvatar(name: name, size: AvatarLayout.listSize)
                } preview: {
                    Text(localized("End-to-end encrypted"))
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("private-messages-inbox-" + row.id)
        }
        if search.isEmpty && privateInbox.next != nil {
            Button(localized("Load more conversations")) { Task { await privateInbox.load(state, more: true) } }
                .disabled(privateInbox.busy)
        }
        ForEach(privateRooms) { room in
            Button {
                guard showsPrivateInbox, privateInbox.rooms.contains(room) else { return }
                openGroup?(.init(room: room))
            } label: {
                ConversationRowLayout(title: room.title, date: nil, showsDisclosure: selectedGroup == nil,
                    selected: selectedGroup == room.id, attribution: nil) {
                    MemberAvatar(name: room.title, size: AvatarLayout.listSize)
                } preview: {
                    Text(localized(room.invited ? "Group invitation" : "End-to-end encrypted"))
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("private-messages-group-" + room.id.roomID)
        }
        if search.isEmpty && privateInbox.roomNext != nil {
            Button(localized("Load more groups")) { Task { await privateInbox.loadRooms(state, more: true) } }
                .disabled(privateInbox.roomBusy)
        }
        if search.isEmpty && privateInbox.roomFailed {
            Button(localized("Refresh encrypted conversations")) { Task { await privateInbox.loadRooms(state) } }
                .disabled(privateInbox.roomBusy)
        }
        if search.isEmpty { encryptedInboxStatus }
    }

    @ViewBuilder private var encryptedInboxStatus: some View {
        switch privateInbox.setup {
        case let .existing(device, available):
            Text(localized("Messages is active on another device.")).foregroundStyle(.secondary)
                .accessibilityIdentifier("private-messages-previous-device")
            if available {
                Button(localized("Use this device")) { replacement = device }
                    .disabled(privateInbox.busy)
            }
        case let .credentialUnconfirmed(ids):
            PrivateMessagesCredentialRecovery(ids: ids, busy: privateInbox.busy) { id in
                guard showsPrivateInbox else { return }
                Task { await privateInbox.load(state, retryCredentialSetup: true, revoking: id) }
            }
        case .failed:
            Button(localized("Try Messages setup again")) { Task { await privateInbox.load(state) } }
                .disabled(privateInbox.busy)
        default: EmptyView()
        }
        if privateInbox.listFailed {
            Button(localized("Refresh encrypted conversations")) { Task { await privateInbox.load(state) } }
                .disabled(privateInbox.busy)
        }
    }
    @ViewBuilder private var savedEntryRows: some View {
        ForEach(listRows.filter { !$0.target.isCommunity }) { entry in
            selectableRow(entry)
        }
        ForEach(listRows.filter { $0.target.isCommunity }) { entry in
            selectableRow(entry).buttonStyle(.plain)
        }
    }
    private func collectionRow<Content: View>(_ destination: PostsCollectionDestination,
                                              @ViewBuilder label: () -> Content) -> some View {
        Button { openCollection(destination) } label: {
            label().foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    private func loadFolderChoices() async {
        guard folderReadIdentity.active, let owner = state.currentMemberIdentity else { return }
        let read = folderMenu.begin(scope: state.personalPresentationScope, owner: owner)
        let fence = state.presentationPublicationFence()
        // The bounded channel inventory can start with eight hidden links.
        // The older wire can contain two private Phone service shortcuts.
        let limit = isCommunities ? (!LinkedWebsiteAvailability.enabled ? 9 : 1) : 3
        do {
            let (archive, deleted) = try await state.withCurrentMemberSession(admittedUnder: fence) { api in
                let archive = try await api.messagesEntries(owner: owner, folder: .archive, section: isCommunities ? .communities : .messages, limit: limit)
                try Task.checkCancellation()
                let deleted = try await api.messagesEntries(owner: owner, folder: .trash, section: isCommunities ? .communities : .messages, limit: limit)
                return (archive, deleted)
            }
            guard !Task.isCancelled, folderReadIdentity.active, state.canPublishPresentation(fence) else { return }
            folderMenu.publish(archive: archive, deleted: deleted, for: read, scope: state.personalPresentationScope)
        } catch {
            guard !Task.isCancelled, folderReadIdentity.active, state.canPublishPresentation(fence) else { return }
            // A failed existence read is not empty proof. Keep established
            // choices; first-load failure still permits ordinary folder retry.
            folderMenu.failed(for: read, scope: state.personalPresentationScope)
        }
    }
    @ViewBuilder private func selectableRow(_ entry: MessagesRootEntry) -> some View {
        if editMode.isEditing {
            rowLabel(entry).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .accessibilityElement(children: .combine).tag(entry.id)
                .accessibilityIdentifier("select-message-entry-" + entry.target.key)
        } else if let chat = entry.chat, selectedChat == chat.id {
            entryRow(entry)
                .listRowBackground(Color(uiColor: .secondarySystemFill))
                .accessibilityAddTraits(.isSelected)
        } else { entryRow(entry) }
    }
    @ViewBuilder private func rowLabel(_ entry: MessagesRootEntry) -> some View {
        if case .xenforoConversation = entry.target, let website = entry.website {
            MessagesConversationRow(entry: entry, website: website, sourceAvailable: isCurrentList && model.loaded && !model.sourceBusy,
                showsDisclosure: !editMode.isEditing,
                retainedOwner: websiteReaders[website.id] ?? state.websiteReaders[website.id],
                retainOwner: retainWebsiteReader ?? state.retainWebsiteReader,
                sourceAccessLost: {
                    model.discardSourcePresentation(for: website)
                    if originatingTab == .messages { state.personalPresentation.messagesInbox.discardSourcePresentation(for: website) }
                })
        } else if let chat = entry.chat {
            ChatRow(chat: chat, selected: selectedChat == chat.id,
                showsDisclosure: !editMode.isEditing && usesFoldersParent)
        }
        else if let website = entry.website {
            MessagesWebsiteRow(website: website, sourceAvailable: isCurrentList && model.loaded,
                channelRow: isCommunities,
                retainedOwner: websiteReaders[website.id] ?? state.websiteReaders[website.id],
                retainOwner: retainWebsiteReader ?? state.retainWebsiteReader)
        } else if let group = entry.group {
            if isCommunities {
                SwiftUI.Label {
                    Text(verbatim: group.name)
                } icon: {
                    if let connection = state.connection, connection.baseURL.absoluteString == group.origin,
                       connection.accountID == group.accountID, let account = connection.account {
                        AccountCommunityImage(account: account, size: 24)
                    } else {
                        AvatarView(name: group.name, identity: "account:" + group.accountID,
                            size: 24, shape: .roundedSquare, fallback: .forum)
                    }
                }
            } else {
                CommunityEntryLabel(community: .init(origin: group.origin, accountID: group.accountID, name: group.name, destination: .community))
            }
        }
    }
    private func entryRow(_ entry: MessagesRootEntry) -> some View {
        entryWithSwipeActions(entry)
            .contextMenu {
                filingContextActions(entry)
                if let link = entry.website {
                    Button("Website settings", systemImage: "gearshape") {
                        guard isCurrentList else { return }
                        websiteScope = state.personalPresentationScope
                        website = link
                    }
                }
            }
    }
    @ViewBuilder private func filingContextActions(_ entry: MessagesRootEntry) -> some View {
        NativeFilingButton(presentation: filingAction) {
            file([entry.id], into: folder == .inbox ? .archive : .inbox)
        }
        if entry.canPermanentlyDelete {
            NativeFilingButton(presentation: .deletePermanently, role: .destructive) {
                confirmPermanentDeletion(entry.target)
            }
        }
        if folder != .trash, entry.target.canDeleteFromMessages {
            NativeFilingButton(presentation: .delete, role: .destructive) { deleting = [entry.id] }
        }
    }
    private func entryWithSwipeActions(_ entry: MessagesRootEntry) -> some View {
        entryNavigation(entry)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                NativeFilingButton(presentation: filingAction) {
                    file([entry.id], into: folder == .inbox ? .archive : .inbox)
                }.labelStyle(.titleAndIcon)
                if entry.canPermanentlyDelete {
                    NativeFilingButton(presentation: .deletePermanently, role: .destructive) {
                        confirmPermanentDeletion(entry.target)
                    }.labelStyle(.titleAndIcon)
                }
                if folder != .trash, entry.target.canDeleteFromMessages {
                    // Confirmation owns removal; a swipe must not remove the row first.
                    NativeFilingButton(presentation: .delete) { deleting = [entry.id] }
                        .labelStyle(.titleAndIcon)
                }
            }
    }
    @ViewBuilder private func entryNavigation(_ entry: MessagesRootEntry) -> some View {
        if let chat = entry.chat {
            // The row owns its date-line disclosure. iOS 18 retains a second
            // List accessory even when NavigationLink's indicator is hidden.
            // A native row Button pushes the same typed destination instead.
            Button { open(ChatDestination(chatID: chat.id, messageID: nil)) } label: {
                rowLabel(entry).foregroundStyle(.primary)
            }.buttonStyle(.plain).accessibilityIdentifier(identifier(entry))
        } else if let route = WebsiteReaderEntryRoute(entry: entry, state: state) {
            if isCommunities {
                Button { openWebsite(route) } label: {
                    rowLabel(entry).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.accessibilityIdentifier(identifier(entry))
            } else if case .xenforoConversation = entry.target {
                Button { openWebsite(route) } label: {
                    rowLabel(entry).foregroundStyle(.primary)
                }.buttonStyle(.plain).accessibilityIdentifier(identifier(entry))
            } else {
                NavigationLink(value: route) { rowLabel(entry) }.accessibilityIdentifier(identifier(entry))
            }
        } else {
            Button {
                if let group = entry.group, let origin = URL(string: group.origin) {
                    let target = AccountConnection(baseURL: origin, accountID: group.accountID, account: nil)
                    let admitted = state.presentationPublicationFence()
                    noteMessagesCommunityUse(entry.target, row: entry, state: state, admittedUnder: admitted)
                    Task { await state.openCommunity(target) }
                }
            } label: { rowLabel(entry).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier(entry))
        }
    }
    private func identifier(_ entry: MessagesRootEntry) -> String {
        switch entry.target {
        case .chat(let chat): "chat-" + chat.chatID
        case .texts, .faxes: "retired-phone-service"
        case .website(let id): "linked-website-" + id
        case .group(let account, _): "community-link-" + account
        case .xenforoConversation: "message-selection-" + entry.target.key
        }
    }
    private func refresh(explicitlyRequested: Bool = true) async {
        if isCommunities {
            await load(explicitlyRequested: explicitlyRequested)
            return
        }
        async let native: Void = load(explicitlyRequested: explicitlyRequested)
        async let sources: Void = model.loadSources(state: state, folder: folder, query: search, explicitlyRequested: explicitlyRequested)
        _ = await (native, sources)
    }
    private func load(more: Bool = false, explicitlyRequested: Bool = true) async {
        guard isCurrentList else {
            if MessagesFilingPresentation.canRetain(state) { suspendReads() }
            else { reset() }
            return
        }
        selection = []; editMode = .inactive
        await model.load(state: state, folder: folder, query: search, more: more,
                         explicitlyRequested: explicitlyRequested)
        if isCommunities, folder == .inbox, search.isEmpty, model.loaded, !model.failed {
            websiteLinksChanged?(rows.compactMap(\.website))
        }
    }
    private func confirmPermanentDeletion(_ target: MessagesEntryTarget) {
        guard isCurrentList, folder == .trash, !model.busy, let row = rows.first(where: { $0.target == target }),
              row.canPermanentlyDelete, let owner = state.currentMemberIdentity else { return }
        permanentlyDeleting = .init(target: target, owner: owner, scope: state.personalPresentationScope,
                                    fence: state.presentationPublicationFence())
    }
    private func file(_ targets: Set<MessagesEntryTarget>, into folder: MessagesFolder) {
        guard isCurrentList else { return }
        model.file(targets, into: folder, state: state); selection = []; editMode = .inactive
    }
    private var selectedReadTargets: [Chat] { rows.filter { selection.contains($0.id) }.compactMap(\.chat).filter { $0.form.isLive && $0.latestMessage != nil } }

    private func searchChatTitle(_ id: ChatLocator) -> String {
        let chat = model.chatPreview(id, in: state)
            ?? state.personalPresentation.messagesInbox.chatPreview(id, in: state)
            ?? state.chats.first { $0.id == id }
        return chat.map(state.chatTitle) ?? localized("Message")
    }

    private func markRead() {
        guard isCurrentList, readTask == nil, !selection.isEmpty, selectedReadTargets.count == selection.count else { return }
        let chats = selectedReadTargets
        let fence = state.presentationPublicationFence()
        let scope = state.personalPresentationScope
        let tab = state.selectedTab
        readFailed = false
        readTask = Task {
            defer { readTask = nil }
            do {
                for chat in chats {
                    guard !Task.isCancelled, scope == state.personalPresentationScope, tab == state.selectedTab,
                          let message = chat.latestMessage else { return }
                    try await state.withCurrentMemberSession(admittedUnder: fence) { try await $0.markChatRead(chatID: chat.id, messageID: message.id) }
                }
                guard !Task.isCancelled, scope == state.personalPresentationScope, tab == state.selectedTab else { return }
                selection = []; editMode = .inactive
                _ = await state.refreshNotifications()
            } catch {
                if !Task.isCancelled, scope == state.personalPresentationScope, tab == state.selectedTab { readFailed = true }
            }
        }
    }
    private var filingActionsDisabled: Bool { !isCurrentList || selection.isEmpty || model.busy || readTask != nil }

    private var selectionActions: some View {
        Group {
            NativeFilingButton(presentation: filingAction, selectionToolbar: true) {
                file(selection, into: folder == .inbox ? .archive : .inbox)
            }
            .accessibilityIdentifier(folder == .inbox ? "messages-selection-archive" : "messages-selection-restore")
            Spacer()
            if selectedReadTargets.count == selection.count {
                Button { markRead() } label: {
                    NativeFilingToolbarLabel(title: localized("Mark as read"), symbol: "envelope.open")
                }
                .accessibilityLabel("Mark as read").accessibilityIdentifier("mark-chats-read")
                Spacer()
            }
            if folder == .trash, selection.count == 1, let target = selection.first,
               rows.first(where: { $0.target == target })?.canPermanentlyDelete == true {
                NativeFilingButton(presentation: .deletePermanently, role: .destructive, selectionToolbar: true) { confirmPermanentDeletion(target) }
                    .accessibilityIdentifier("messages-selection-delete-permanently")
            }
            if folder != .trash, selection.allSatisfy(\.canDeleteFromMessages) {
                NativeFilingButton(presentation: .delete, role: .destructive, selectionToolbar: true) { deleting = selection }
                    .accessibilityIdentifier("messages-selection-delete")
            }
        }
        .disabled(filingActionsDisabled)
    }


    private func suspendReads() {
        model.suspendReads()
        if originatingTab == .messages { state.personalPresentation.messagesInbox.suspendReads() }
        history.cancel(); readTask?.cancel(); readTask = nil
    }

    private func reset(preservingWebsite: Bool = false) {
        search = ""; searchPresented = false
        folderMenu.clear()
        if !usesPersonalFollowingModel { localModel.clear() }
        if originatingTab == .messages { state.personalPresentation.messagesInbox.suspendReads() }
        history.clear(); readTask?.cancel(); readTask = nil; readFailed = false
        selection = []; deleting = []; permanentlyDeleting = nil; editMode = .inactive
        historySettings = nil
        historyConsent = nil
        showsHistoryConsent = false
        if !preservingWebsite { website = nil; websiteScope = nil }
    }

    private func openHistorySettings() {
        guard showsHistorySettings else { return }
        historySettings = .init(scope: state.personalPresentationScope, fence: state.presentationPublicationFence())
    }
}

// The source owns its Conversation index locator and creation capability.
// Discover only that typed locator; the existing reader owns index/New message.
private struct MessagesSourceInboxDestination: View {
    @Environment(AppState.self) private var state
    let link: LinkedWebsite
    @State private var index: XenForoConversationIndex?
    @State private var context: WebsiteReaderContext?
    @State private var failed = false
    @State private var retry = 0
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let revision: Int
        let retry: Int
    }
    private var identity: ReadIdentity {
        .init(scope: state.personalPresentationScope, revision: state.websiteConnectionsRevision, retry: retry)
    }
    var body: some View {
        Group {
            if let index, let context, context.permitsPublication(in: state),
               state.connectedWebsites.contains(where: { $0 == link && $0.read_mode == .server }) {
                LinkedWebsiteReaderView(link: link, initialURL: index.url, admittedScope: context.scope,
                    owner: state.retainedWebsiteReader(link: link, context: context), retainOwner: state.retainWebsiteReader)
            } else if failed {
                ContentUnavailableView {
                    SwiftUI.Label("Messages unavailable", systemImage: "exclamationmark.bubble")
                } actions: { Button("Try again") { retry += 1 } }
            } else { ProgressView().accessibilityLabel("Loading") }
        }
        .task(id: identity) {
            index = nil; failed = false
            let admitted = WebsiteReaderContext(state: state)
            guard link.read_mode == .server, link.hasVerifiedWebsiteIdentity,
                  state.connectedWebsites.contains(where: { $0 == link }), admitted.permitsPublication(in: state) else { failed = true; return }
            do {
                let root = try await state.withWebsiteReaderSession(admittedUnder: admitted) {
                    try await $0.readLinkedWebsite(link, url: link.base_url, presentation: .identity)
                }
                guard !Task.isCancelled, admitted.permitsPublication(in: state), root.state == .ready,
                      root.source_name == link.source_name, let locator = root.direct_messages,
                      websiteReaderAddress(locator.url, baseURL: link.base_url) == locator.url else {
                    if !Task.isCancelled, admitted.permitsPublication(in: state) { failed = true }
                    return
                }
                context = admitted; index = locator
            } catch {
                if !Task.isCancelled, admitted.permitsPublication(in: state) { failed = true }
            }
        }
    }
}

// The index supplies these
// optional facts; rendering and image retrieval never open a private detail page.
private struct MessagesConversationRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let entry: MessagesRootEntry
    let website: LinkedWebsite
    let sourceAvailable: Bool
    let showsDisclosure: Bool
    let retainedOwner: WebsiteReaderOwner?
    let retainOwner: ((WebsiteReaderOwner) -> Void)?
    let sourceAccessLost: () -> Void
    @State private var fallbackOwner: WebsiteReaderOwner?
    private struct ReadIdentity: Equatable {
        let entry: MessagesRootEntry
        let fence: AppState.PresentationPublicationFence
        let scope: PersonalPresentation.Scope
        let active: Bool
    }
    private var readIdentity: ReadIdentity {
        .init(entry: entry, fence: state.presentationPublicationFence(), scope: state.personalPresentationScope,
            active: sourceAvailable && scenePhase == .active && MessagesFilingPresentation.allowed(state))
    }
    private var owner: WebsiteReaderOwner? {
        if let reader = retainedOwner, !reader.retired, reader.link == website, reader.link.base_url == website.base_url,
           reader.link.source_name == website.source_name { return reader }
        guard let reader = fallbackOwner, !reader.retired, reader.link == website, reader.link.base_url == website.base_url,
              reader.link.source_name == website.source_name else { return nil }
        return reader
    }
    private var participants: String? {
        entry.conversation?.participants.isEmpty == false ? entry.conversation?.participants.map(\.name).joined(separator: ", ") : nil
    }
    private var subject: String { entry.selectionLabel ?? localized("Direct messages") }
    private var people: [XenForoConversationParticipant] { Array((entry.conversation?.participants ?? []).prefix(3)) }
    private func photo(_ person: XenForoConversationParticipant) -> CGImage? {
        guard owner?.context?.permitsRetention(in: state) == true else { return nil }
        return owner?.conversationParticipantImage(person)
    }
    private var communityImage: CGImage? {
        guard owner?.context?.permitsRetention(in: state) == true, let page = owner?.identityPage else { return nil }
        return owner?.image(.community, on: page)
    }
    @ViewBuilder private func participantAvatar(_ index: Int, size: CGFloat) -> some View {
        let person = people[index]
        AvatarView(name: person.name, identity: website.id + ":" + (person.profile?.member.value ?? entry.target.key + ":" + String(index)),
            size: size, image: photo(person))
            .overlay { Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 1) }
    }
    private var avatar: some View {
        let size = AvatarLayout.listSize
        return ZStack {
            AvatarShape.roundedSquare.fill(Color(uiColor: .secondarySystemFill))
            // Reuse Following's channel tile; people retain circular portraits.
            AvatarView(name: website.name, identity: website.base_url, size: size,
                shape: .roundedSquare, image: communityImage, imageContentMode: .fit, fallback: .forum)
                .saturation(0.15).opacity(0.45)
            if people.count == 1 {
                participantAvatar(0, size: size * 0.68)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(3)
            } else if !people.isEmpty {
                ZStack {
                    participantAvatar(0, size: size * 0.56)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    participantAvatar(1, size: size * (people.count == 2 ? 0.56 : 0.42))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: people.count == 2 ? .bottomTrailing : .trailing)
                    if people.count == 3 {
                        participantAvatar(2, size: size * 0.34)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }.padding(3)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
    private var sourceAccessibilityValue: String {
        return website.name
    }
    var body: some View {
        ConversationRowLayout(title: participants ?? subject,
            date: (entry.conversation?.updated_at ?? entry.conversation?.created_at)?.basstokDate,
            showsDisclosure: showsDisclosure, unread: entry.unread, attribution: nil) {
            avatar
        } preview: {
            VStack(alignment: .leading, spacing: 2) {
                if participants != nil { Text(verbatim: subject).font(.subheadline).fontWeight(.medium).lineLimit(1) }
                if let preview = entry.conversation?.preview {
                    Text(verbatim: preview)
                        .font(.subheadline).lineLimit(2)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: sourceAccessibilityValue))
        .task(id: readIdentity) {
            let read = readIdentity
            guard read.active, entry.conversation != nil else { return }
            if owner == nil {
                // Several visible Conversations from one website share its
                // existing bounded image owner; rows never retire each other.
                fallbackOwner = state.retainedWebsiteReader(link: website, context: WebsiteReaderContext(state: state))
            }
            guard let owner else { return }
            owner.enter(under: WebsiteReaderContext(state: state), in: state)
            guard owner.admit(in: state, scope: read.scope) != nil else { return }
            retainOwner?(owner)
            do {
                try await owner.readConversationImages(entry, in: state) {
                    guard read == readIdentity, !Task.isCancelled else { return }
                    sourceAccessLost()
                }
            }
            catch let error as BasstokAPIError where [401, 403, 404, 421].contains(error.status) {
                guard read == readIdentity, !Task.isCancelled else { return }
                sourceAccessLost()
            } catch { /* Keep the current row and previously decoded image on transient failure. */ }
        }
    }
}



// The Communities link owner retains identity and proven pixels across rows
// and readers. Only this visible row starts its light identity read.
private struct MessagesWebsiteRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let website: LinkedWebsite
    let sourceAvailable: Bool
    var channelRow = false
    private struct ReadIdentity: Equatable {
        let website: LinkedWebsite
        let rootURL: String
        let fence: AppState.PresentationPublicationFence
        let scope: PersonalPresentation.Scope
        let tab: AppTab
        let active: Bool
        let revision: Int
    }
    let retainedOwner: WebsiteReaderOwner?
    let retainOwner: ((WebsiteReaderOwner) -> Void)?
    @State private var fallbackOwner: WebsiteReaderOwner?
    @State private var visible = false
    private var owner: WebsiteReaderOwner? {
        if let retainedOwner, !retainedOwner.retired, retainedOwner.link == website,
           retainedOwner.link.base_url == website.base_url, retainedOwner.link.source_name == website.source_name { return retainedOwner }
        return fallbackOwner
    }
    private var readIdentity: ReadIdentity {
        .init(website: website, rootURL: website.base_url, fence: state.presentationPublicationFence(),
            scope: state.personalPresentationScope, tab: state.selectedTab,
            active: visible && sourceAvailable && scenePhase == .active && MessagesFilingPresentation.allowed(state),
            revision: owner?.identityReadRevision ?? 0)
    }
    private var displayed: WebsiteReaderPage? {
        guard let owner, !owner.retired, owner.link == website, owner.link.base_url == website.base_url,
              owner.link.source_name == website.source_name, owner.context?.permitsRetention(in: state) == true else { return nil }
        return owner.identityPage
    }
    private var communityImage: CGImage? { displayed.flatMap { owner?.image(.community, on: $0) } }
    private var viewerImage: CGImage? { displayed.flatMap { owner?.image(.viewer, on: $0) } }
    private var channelName: String {
        let name = displayed?.community?.name ?? website.name
        // One installation can have independently authorized logins. Keep the
        // ordinary channel name clean unless its login needs disambiguation.
        guard website.hasVerifiedWebsiteIdentity, let username = website.source_name,
              state.connectedWebsites.contains(where: { $0.id != website.id && $0.base_url == website.base_url }) else { return name }
        return name + " · " + username
    }

    var body: some View {
        Group {
            if channelRow {
                // Following uses the same native Label as its other Channels.
                // The row still opens the exact WebsiteReaderEntryRoute.
                SwiftUI.Label {
                    Text(verbatim: channelName)
                } icon: {
                    AvatarView(name: website.name, identity: website.base_url, size: 24, shape: .roundedSquare,
                        image: communityImage, imageContentMode: .fit, fallback: .forum)
                }
            } else {
                HStack(spacing: 12) {
                    avatar
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayed?.community?.name ?? website.name).font(.headline)
                        Text(displayed?.community?.description ?? URL(string: website.base_url)?.host ?? website.base_url)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task(id: readIdentity) { await loadPresentation(for: readIdentity) }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    private var avatar: some View {
        AvatarView(name: website.name, identity: website.base_url, shape: .roundedSquare,
            image: communityImage, imageContentMode: .fit)
            .overlay(alignment: .bottomTrailing) {
                if let viewer = viewerImage {
                    AvatarView(name: "", identity: website.id, size: 20, image: viewer)
                        .overlay { Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2) }
                        .offset(x: 4, y: 4)
                }
            }
    }

    @MainActor private func loadPresentation(for read: ReadIdentity) async {
        guard website.read_mode == .server, read.active else { return }
        if owner == nil || owner?.retired == true || owner?.link != website ||
            owner?.link.base_url != website.base_url || owner?.link.source_name != website.source_name {
            fallbackOwner?.retire()
            fallbackOwner = WebsiteReaderOwner(link: website)
        }
        guard let owner, !Task.isCancelled, read == readIdentity else { return }
        // A newly connected login retains its reader from Account. Enter this
        // visible surface before admitting its scoped identity/image reads.
        owner.enter(under: WebsiteReaderContext(state: state), in: state)
        guard let context = owner.admit(in: state, scope: read.scope) else { return }
        retainOwner?(owner)
        let selected = website
        let presentation = owner.sourcePresentationIdentity
        func current() -> Bool {
            !Task.isCancelled && read == readIdentity && context.permitsPublication(in: state) &&
                !owner.retired && owner.context == context && owner.link == selected && owner.sourcePresentationIdentity == presentation
        }
        do {
            let page = try await state.withWebsiteReaderSession(admittedUnder: context) { api in
                try await api.readLinkedWebsite(selected, url: selected.base_url, presentation: .identity)
            }
            guard current() else { return }
            if page.state == .needsSignIn || page.state == .needsInteraction ||
                page.state == .ready && page.source_name != selected.source_name {
                owner.clearSourceEditing(); return
            }
            guard page.state == .ready else { return }
            owner.rememberIdentity(page)
            for target in [WebsiteImageTarget.community, .viewer] {
                guard current() else { return }
                do { try await owner.readImage(target, on: page, in: state) }
                catch { if !current() { return } }
            }
        } catch {
            guard current() else { return }
            if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                owner.clearSourceEditing()
            }
            // A failed refresh is not absence of a logo/photo. Existing exact
            // source proof keeps its bounded presentation until replacement.
        }
    }

}

// Disposable visibility only. A visible menu always offers Inbox, Archive and Deleted.
struct MessagesFolderMenuState {
    enum Presence: Equatable { case unknown, empty, present, incomplete, unavailable }
    struct Read: Equatable {
        let id = UUID()
        let scope: PersonalPresentation.Scope
        let owner: MemberIdentity
    }
    private var read: Read?
    private var archive = Presence.unknown
    private var deleted = Presence.unknown

    mutating func clear() { read = nil; archive = .unknown; deleted = .unknown }
    mutating func begin(scope: PersonalPresentation.Scope, owner: MemberIdentity) -> Read {
        if read?.scope != scope || read?.owner != owner { clear() }
        let current = Read(scope: scope, owner: owner)
        read = current
        return current
    }
    mutating func publish(archive: MessagesEntryPage, deleted: MessagesEntryPage, for read: Read,
                          scope: PersonalPresentation.Scope, knownArchive: MessagesEntryPage? = nil,
                          knownDeleted: MessagesEntryPage? = nil) {
        guard self.read == read, scope == read.scope, archive.owner == read.owner, deleted.owner == read.owner,
              knownArchive.map({ $0.owner == read.owner }) ?? true,
              knownDeleted.map({ $0.owner == read.owner }) ?? true else { return }
        func presence(_ page: MessagesEntryPage, conversationsOnly: Bool = false) -> Presence {
            if page.items.contains(where: { row in
                if row.target == .texts || row.target == .faxes { return false }
                if !conversationsOnly { return true }
                if case .xenforoConversation = row.target { return true }
                return false
            }) { return .present }
            if page.nextCursor != nil { return .incomplete }
            return page.conversationIndexFailures.isEmpty ? .empty : .unavailable
        }
        func combined(_ inventory: MessagesEntryPage, _ known: MessagesEntryPage?) -> Presence {
            let primary = presence(inventory)
            guard let known else { return primary }
            let conversations = presence(known, conversationsOnly: true)
            if primary == .present || conversations == .present { return .present }
            if primary == .incomplete || conversations == .incomplete { return .incomplete }
            if primary == .unavailable || conversations == .unavailable { return .unavailable }
            return .empty
        }
        self.archive = combined(archive, knownArchive); self.deleted = combined(deleted, knownDeleted)
    }
    mutating func failed(for read: Read, scope: PersonalPresentation.Scope) {
        guard self.read == read, scope == read.scope else { return }
        if archive == .unknown || archive == .empty { archive = .unavailable }
        if deleted == .unknown || deleted == .empty { deleted = .unavailable }
    }
    func isConfirmedEmpty(_ folder: MessagesFolder, scope: PersonalPresentation.Scope) -> Bool {
        guard read?.scope == scope else { return false }
        switch folder {
        case .inbox: return false
        case .archive: return archive == .empty
        case .trash: return deleted == .empty
        }
    }
    func isVisible(selected: MessagesFolder, scope: PersonalPresentation.Scope, showUnavailable: Bool = true) -> Bool {
        guard selected == .inbox else { return true }
        guard read?.scope == scope else { return false }
        func visible(_ presence: Presence) -> Bool {
            switch presence {
            case .present, .incomplete: return true
            case .unavailable: return showUnavailable
            case .unknown, .empty: return false
            }
        }
        return visible(archive) || visible(deleted)
    }
}

private struct MessageSearchTaskIdentityForRoot: Equatable {
    let scope: MessageReadScope
    let query: String
    let active: Bool
}


// Reuse the existing source-qualified filing list;
// community browsing never starts an external private-message index read.
struct CommunitiesView: View {
    @Binding var path: NavigationPath
    var transitioningAccount = false
    let websiteEntered: (WebsiteReaderContext) -> Void
    let openNativePost: (CollectedNativePost) -> Void
    @Environment(AppState.self) private var state
    let collectedPosts: TodayPresentation
    @State private var ownHomeSelection: StoryDestination?
    @State private var websiteEntryScope: PersonalPresentation.Scope?
    private var websiteReaders: [String: WebsiteReaderOwner] { state.websiteReaders }

    var body: some View {
        // The existing CommunityShell owns the Posts stack for both native
        // communities and source-qualified website destinations.
            Group {
                if transitioningAccount {
                    Color.clear
                        .navigationTitle(localized("Following"))
                        .navigationBarTitleDisplayMode(.large)
                        .toolbar { NewsPageTitle(subtitle: localized("Following")) }
                } else if state.isAuthenticated && !state.phoneVerificationRequired {
                    MessagesRootList(originatingTab: .communities, newMessage: { path.append(PostsCollectionDestination.join) }, open: { _ in },
                        openCollection: { path.append($0) }, collectedPosts: collectedPosts, openWebsite: { path.append($0) },
                        websiteEntryScope: websiteEntryScope,
                        connectWebsite: connectWebsite, createGroup: createGroup, websiteLinksChanged: { _ in },
                        websiteReaders: websiteReaders, retainWebsiteReader: retainWebsiteReader)
                } else {
                    CommunityJoinOptionsView(createGroup: createGroup)
                        .navigationTitle(localized("Following"))
                }
            }
            .navigationDestination(for: PostsCollectionDestination.self) { destination in
                switch destination {
                case .all, .official:
                    CollectedPostsView(model: collectedPosts, websiteReaders: websiteReaders, openNative: openNativePost,
                        openWebsite: { path.append($0) }, officialOnly: destination == .official)
                case .home:
                    HomeView(path: $path, expandedSelection: $ownHomeSelection, accountPosts: true)
                case .details:
                    ChannelDetailsView(originatingTab: .communities)
                case .join:
                    CommunitySearchView()
                }
            }
            .navigationDestination(for: CollectedWebsitePostRoute.self) { route in
                LinkedWebsiteReaderView(link: route.website, initialURL: route.url,
                    admittedScope: route.context.scope,
                    owner: retainedReader(link: route.website, context: route.context), expectedResource: .thread(route.thread),
                    retainOwner: retainWebsiteReader)
                    .toolbarRole(.editor)
                    .onAppear { websiteEntered(route.context) }
            }
            .navigationDestination(for: WebsiteReaderEntryRoute.self) { route in
                LinkedWebsiteReaderView(link: route.link, initialURL: route.initialURL,
                    admittedScope: route.context.scope,
                    owner: entryReader(route), expectedResource: route.resource,
                    admittedEntry: { admitted in
                        guard state.canPublishPresentation(route.context.fence), admitted.scope == route.context.scope,
                              admitted.permitsPublication(in: state) else { return }
                        noteMessagesCommunityUse(route.target, state: state, admittedUnder: admitted.fence)
                    }, retainOwner: retainWebsiteReader)
                    .toolbarRole(.editor)
                    .onAppear { websiteEntered(route.context) }
            }
            .navigationDestination(for: WebsiteNotificationRoute.self) { route in
                WebsiteNotificationDestination(route: route)
            }
        .sheet(isPresented: Binding(get: { websiteEntryScope != nil }, set: { if !$0 { websiteEntryScope = nil } })) {
            NavigationStack {
                if let websiteEntryScope, websiteEntryScope == state.personalPresentationScope {
                    LinkedWebsiteEntryView(retainOwner: retainWebsiteReader, admittedScope: websiteEntryScope, close: { self.websiteEntryScope = nil })
                }
            }
        }
        .task(id: state.personalPresentationScope) { await state.refreshSavedCommunities() }
        .task(id: state.websiteConnectionsRevision) { try? await state.refreshConnectedWebsites() }
        .onChange(of: state.personalPresentationScope) {
            websiteEntryScope = nil; collectedPosts.reconcile(in: state)
        }
        .onChange(of: state.selectedTab) {
            websiteEntryScope = nil
            if state.selectedTab != .communities { for reader in websiteReaders.values where reader.context?.tab == .communities { reader.leaveReadingStack() } }
        }
        .onChange(of: path.count) { if path.isEmpty { for reader in websiteReaders.values where reader.context?.tab == .communities { reader.leaveReadingStack() } } }
    }

    private func retainWebsiteReader(_ owner: WebsiteReaderOwner) { state.retainWebsiteReader(owner) }

    private func retainedReader(link: LinkedWebsite, context: WebsiteReaderContext) -> WebsiteReaderOwner {
        state.retainedWebsiteReader(link: link, context: context)
    }

    private func entryReader(_ route: WebsiteReaderEntryRoute) -> WebsiteReaderOwner {
        if case .conversation(let conversation)? = route.resource {
            return state.retainedWebsiteConversationReader(link: route.link, context: route.context, conversation: conversation)
        }
        return retainedReader(link: route.link, context: route.context)
    }

    private func connectWebsite() {
        websiteEntryScope = state.personalPresentationScope
    }

    private func createGroup() {
        let scope = state.personalPresentationScope
        Task {
            guard scope == state.personalPresentationScope else { return }
            await state.beginCreation(destination: .community)
        }
    }
}
