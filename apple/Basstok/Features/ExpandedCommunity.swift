import SwiftUI


enum ExpandedDestination: Hashable {
    case content(StoryDestination)
    case chat(ChatDestination)
}

struct ExpandedHomeView: View {
    @Binding var selection: StoryDestination?
    var accountPosts = false
    let openSiteDetails: () -> Void
    @Environment(AppState.self) private var state

    var body: some View {
        NavigationSplitView {
            HomeFeed(
                selection: $selection,
                open: { selection = $0 }, accountPosts: accountPosts, showsStorySidebar: true,
                openSiteDetails: openSiteDetails
            )
            .navigationTitle(accountPosts ? personalSiteTitle(state.connection?.account, in: state) : state.connection?.account?.name ?? localized("News"))
            .navigationBarTitleDisplayMode(.large)
            .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 460)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if state.isCommunityContext { CommunityBackButton() }
                    else if !accountPosts {
                        Button { state.cancelActivityPushNavigation(); state.selectedTab = .messages } label: {
                            SwiftUI.Label(localized("Messages"), systemImage: "chevron.backward")
                        }.accessibilityIdentifier("posts-messages")
                    }
                }
                if state.connection?.account != nil {
                    if !accountPosts, state.isCommunityContext { ToolbarItem(placement: .topBarTrailing) {
                        Button { state.showsAccount = true } label: {
                            SwiftUI.Label(localized("Community details"), systemImage: "info.circle")
                        }
                        .accessibilityIdentifier("community-actions")
                    } }
                    if !state.labels.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) { labelFilter }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    CommunityParticipationAction(state: state, accountPosts: accountPosts)
                }
            }
        } detail: {
            if state.connection?.account == nil {
                CommunityAccessPlaceholder()
            } else if let selection {
                ContentDetailView(destination: selection)
                    .id(selection)
            } else if !state.hasLoadedCurrentContentFeed {
                CommunityFeedLoadingView()
            } else if state.currentContents.isEmpty {
                selectionPlaceholder(
                    title: localized("No posts yet"),
                    message: localized("Posts will appear here."),
                    symbol: "text.bubble"
                )
            } else {
                selectionPlaceholder(
                    title: localized("News"),
                    message: localized("Choose a result to open it here."),
                    symbol: "text.bubble"
                )
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: state.currentContents.map(\.id), initial: true) { _, ids in
            // A link or restored compact navigation may target a post outside
            // this feed page/filter. Its detail read owns access validation.
            guard selection == nil else { return }
            selection = ids.first.map { StoryDestination(contentID: $0, commentID: nil) }
        }
    }

    private var labelFilter: some View {
        Menu {
            Button {
                Task { await state.selectLabel(nil) }
            } label: {
                if state.selectedLabelID == nil {
                    SwiftUI.Label(localized("All posts"), systemImage: "checkmark")
                } else {
                    Text(localized("All posts"))
                }
            }
            ForEach(state.labels) { label in
                Button {
                    Task { await state.selectLabel(label.id) }
                } label: {
                    if state.selectedLabelID == label.id {
                        SwiftUI.Label(label.name, systemImage: "checkmark")
                    } else {
                        Text(label.name)
                    }
                }
            }
        } label: {
            SwiftUI.Label(
                localized("Topics"),
                systemImage: state.selectedLabelID == nil
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .accessibilityLabel(localized("Topics, {0}", state.selectedLabel?.name ?? "all posts"))
        .accessibilityHint(localized("Choose a topic"))
        .accessibilityIdentifier("label-filter")
    }
}

struct ExpandedMessagesView: View {
    @Binding var selection: ChatDestination?
    @Binding var privateSelection: PrivateMessagingInboxRow?
    @Binding var groupSelection: PrivateMessagesGroupDestination?
    @Binding var path: NavigationPath
    @Environment(AppState.self) private var state
    let newMessage: () -> Void
    @State private var firstInboxChat: ChatLocator?

    private var selectionUnavailable: Bool {
        selection.map { state.isChatUnavailable($0.chatID) } ?? false
    }

    var body: some View {
        NavigationSplitView {
            NavigationStack(path: $path) {
                ChatList(
                    selection: $selection,
                    newMessage: newMessage,
                    open: { privateSelection = nil; groupSelection = nil; selection = $0 },
                    openPrivate: { selection = nil; groupSelection = nil; privateSelection = $0 },
                    selectedPrivate: privateSelection?.id,
                    openGroup: { selection = nil; privateSelection = nil; groupSelection = $0 },
                    selectedGroup: groupSelection?.id,
                    inboxDefaultChanged: { first in
                        firstInboxChat = first
                        if privateSelection == nil && groupSelection == nil && (selection == nil || selectionUnavailable) {
                            selectFirstChat()
                        }
                    },
                    openWebsite: { path.append($0) }
                )
                .navigationTitle(localized("Messages"))
                .navigationBarTitleDisplayMode(.large)
                .navigationDestination(for: ChatDestination.self) { ChatDetailView(destination: $0) }
                .navigationDestination(for: WebsiteNotificationRoute.self) { WebsiteNotificationDestination(route: $0) }
            }
        } detail: {
            if let groupSelection, state.isAuthenticated {
                PrivateMessagesGroupDetail(destination: groupSelection,
                    text: state.personalPresentation.privateDraft(for: groupSelection.id, in: state), tabBar: .automatic)
                    .id(groupSelection.id)
            } else if let privateSelection, state.isAuthenticated {
                PrivateMessagesDetail(row: privateSelection,
                    text: state.personalPresentation.privateDraft(for: privateSelection, in: state), tabBar: .automatic)
                    .id(privateSelection.id)
            } else if let selection, state.isAuthenticated {
                ChatDetailView(destination: selection, showsNavigationTitle: false, normalTabBarVisibility: .automatic)
                    .id(selection)
            } else {
                selectionPlaceholder(
                    title: state.isAuthenticated ? localized("Choose a chat") : localized("Messages"),
                    message: state.isAuthenticated
                        ? localized("Select a chat to keep its messages alongside your message list.")
                        : localized("Recover your account to see your messages."),
                    symbol: "bubble.left.and.bubble.right"
                )
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: selectionUnavailable) {
            if selectionUnavailable { selectFirstChat() }
        }
        .onChange(of: selection) {
            if selection != nil { privateSelection = nil; groupSelection = nil }
        }
    }

    private func selectFirstChat() {
        selection = firstInboxChat.flatMap {
            state.isAuthenticated && !state.isChatUnavailable($0) ? ChatDestination(chatID: $0, messageID: nil) : nil
        }
    }

}

struct ExpandedActivityView: View {
    @Binding var selection: ExpandedDestination?
    @Environment(AppState.self) private var state

    var body: some View {
        NavigationSplitView {
            ActivityList { notification in
                if notification.kind == .email, let email = notification.email {
                    state.requestedEmailDestination = email
                    if !state.isCommunityContext { state.selectedTab = .email }
                } else { selection = destination(for: notification) }
                Task { await state.openNotification(notification) }
            }
            .navigationTitle(localized("Activity"))
            .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 460)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DestinationBackButton(destination: .home, title: localized("News")) }
                if state.isAuthenticated,
                   !state.activity.items.isEmpty,
                   !state.pushAuthorizationDenied {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await state.enablePushNotifications() }
                        } label: {
                            SwiftUI.Label(localized("Enable notifications"), systemImage: "bell.badge")
                        }
                        .accessibilityIdentifier("enable-notifications")
                    }
                }
            }
        } detail: {
            switch selection {
            case let .content(destination):
                ContentDetailView(destination: destination)
                    .id(destination)
            case let .chat(destination):
                ChatDetailView(destination: destination)
                    .id(destination)
            case nil:
                selectionPlaceholder(
                    title: localized("Choose an update"),
                    message: localized("Select an update to return to the exact Content or Message."),
                    symbol: "bell"
                )
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: state.activity.items.map(\.id), initial: true) { _, _ in
            guard selection == nil else { return }
            selection = state.activity.items.first.flatMap(destination(for:))
        }
    }

    private func destination(for notification: BasstokNotification) -> ExpandedDestination? {
        switch notification.kind {
        case .contentComment:
            guard let contentID = notification.contentID else { return nil }
            return .content(StoryDestination(
                contentID: contentID,
                commentID: notification.commentID
            ))
        case .message:
            guard let chatID = notification.chatID else { return nil }
            return .chat(ChatDestination(
                chatID: chatID,
                messageID: notification.messageID
            ))
        case .email, .phoneText, .phoneFax, .linkedWebsite:
            return nil
        }
    }
}

struct ExpandedSearchView: View {
    @Binding var query: String
    @Binding var selection: StoryDestination?
    @Environment(AppState.self) private var state

    var body: some View {
        NavigationSplitView {
            SearchResults(
                query: query,
                selection: $selection,
                open: { selection = $0 }
            )
            .navigationTitle(localized("Search"))
            .navigationBarTitleDisplayMode(.large)
            .navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 480)
            .searchable(
                text: $query,
                prompt: localized("Search")
            )
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DestinationBackButton(destination: .home, title: state.connection?.account?.name ?? localized("News")) }
            }

        } detail: {
            if let selection {
                ContentDetailView(destination: selection)
                    .id(selection)
            } else {
                selectionPlaceholder(
                    title: localized("Search"),
                    message: localized("Choose a result to open it here."),
                    symbol: "magnifyingglass"
                )
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: state.storySearch.results) { _, results in
            if let selection, results.contains(where: {
                $0.contentID == selection.contentID && $0.commentID == selection.commentID
            }) { return }
            selection = results.first.map { StoryDestination(contentID: $0.contentID, commentID: $0.commentID) }
        }
    }
}

private func selectionPlaceholder(title: String, message: String, symbol: String) -> some View {
    ContentUnavailableView {
        SwiftUI.Label(title, systemImage: symbol)
    } description: {
        Text(message)
            .foregroundStyle(Color.primary.opacity(0.72))
    }
}
