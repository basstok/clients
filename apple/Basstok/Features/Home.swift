import PhotosUI
import AVKit
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// The inspected News masthead uses
// two large lines. Native toolbar placements own layout, collapse and lifetime;
// the destination's navigationTitle retains its compact and Back-button meaning.
struct NewsPageTitle: ToolbarContent {
    let subtitle: String

    var body: some ToolbarContent {
        if #available(iOS 26, *) {
            ToolbarItem(placement: .largeTitle) {
                Text("News").font(.largeTitle.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ToolbarItem(placement: .largeSubtitle) {
                Text(verbatim: subtitle)
                    .font(.largeTitle.weight(.heavy)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// Story and external Thread keep their exact targets; only their reading
// typography is shared.
struct NewsStoryHeading: View {
    let title: String
    var excerpt: String? = nil
    var identifier = ""
    var excerptIdentifier = ""
    var newsWeight = true
    var headlineFont: Font? = nil
    var excerptLineLimit = 3
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).font(headlineFont ?? .title2.weight(newsWeight ? .heavy : .bold)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: newsWeight)
                .accessibilityIdentifier(identifier)
            if let excerpt, !excerpt.isEmpty {
                Text(verbatim: excerpt).font(.subheadline).foregroundStyle(.secondary).lineLimit(excerptLineLimit)
                    .accessibilityIdentifier(excerptIdentifier)
            }
        }
    }
}

// One article hierarchy for a native
// Story and a source-proven opener. Callers retain their typed author/actions.
struct NewsArticleHeader<Byline: View>: View {
    let sourceName: String
    let title: String
    var sourceIdentifier = ""
    var titleIdentifier = ""
    @ViewBuilder var byline: () -> Byline

    var body: some View {
        VStack(spacing: 16) {
            Text(verbatim: sourceName).font(.title.weight(.heavy))
                .accessibilityIdentifier(sourceIdentifier)
            if !title.isEmpty {
                Text(verbatim: title).font(.largeTitle.weight(.heavy))
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier(titleIdentifier)
            }
            byline()
        }
        .multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }
}

// A presentation shell only; native and source callers own their exact actions.
struct NewsMoreMenu<Actions: View>: View {
    let identifier: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        Menu {
            actions()
        } label: {
            MoreActionsLabel()
        }
        .accessibilityLabel(localized("More"))
        .accessibilityIdentifier(identifier)
    }
}










struct CommunityEntryLabel: View {
    @Environment(AppState.self) private var state
    let community: AccountLink

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let connection = state.connection, connection.baseURL.absoluteString == community.origin,
                   connection.accountID == community.accountID, let account = connection.account,
                   account.id == community.accountID {
                    AccountCommunityImage(account: account)
                } else {
                    AvatarView(name: community.name, identity: "account:\(community.accountID)",
                        shape: .roundedSquare, fallback: .forum)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: community.name).font(.headline).foregroundStyle(.primary)
                Text(URL(string: community.origin)?.host ?? community.origin).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}


struct CommunitySearchView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var selectCommunity: (@MainActor (AccountConnection) async throws -> Void)? = nil
    var selectInvitation: ((GroupInvitationLink) -> Void)? = nil
    @State private var address = ""
    @FocusState private var editingAddress: Bool
    @State private var discovery = BasstokAPI()
    @State private var found: AccountConnection?
    @State private var foundInvitation: GroupInvitationLink?
    @State private var looking = false
    @State private var lookupFailed = false
    @State private var opening = false
    @State private var joinFailure: String?
    @State private var resolvedQuery: String?

    private var query: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var completesBasstokDomain: Bool {
        if query.isEmpty { return true }
        guard case .address(let origin)? = try? CommunityJoinDestination.parse(query) else { return false }
        return origin.host == query.lowercased() + ".basstok.com"
    }
    private var savedCommunities: [AccountLink] { state.accountLinks(for: .community) }
    private var canJoin: Bool {
        resolvedQuery == query && (found != nil || foundInvitation != nil) && !looking && !opening
            && state.phase != .connecting
    }

    var body: some View {
        Group {
            List {
                Section {
                    HStack {
                        TextField(completesBasstokDomain ? "name" : "name.basstok.com", text: $address)
                        .accessibilityLabel(localized("Basstok channel address"))
                        .accessibilityIdentifier("community-entry-address")
                        .textContentType(.URL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($editingAddress).submitLabel(.join)
                        .onSubmit { continueAddress() }
                        if completesBasstokDomain {
                            Text(verbatim: ".basstok.com").foregroundStyle(.secondary)
                                .accessibilityIdentifier("community-entry-domain")
                        }
                    }
                } header: {
                    Text(localized("Basstok"))
                } footer: {
                    Text(localized("Enter a Basstok name, a full custom address, or an invitation link."))
                }
                if query.isEmpty {
                    Section {
                        CommunityQRScanButton(selected: scannedDestination, failed: { joinFailure = $0 })
                    }
                }
                if !query.isEmpty {
                    if resolvedQuery == query, let found {
                        CommunityEntryLabel(community: AccountLink(origin: found.baseURL.absoluteString,
                                accountID: found.accountID, name: found.account?.name ?? found.baseURL.host ?? query,
                                destination: .community))
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("community-search-result")
                    }
                    if resolvedQuery == query, let foundInvitation {
                        SwiftUI.Label(foundInvitation.origin.host ?? localized("Private invitation"), systemImage: "person.badge.plus")
                            .accessibilityIdentifier("community-search-invitation")
                    }
                    if resolvedQuery == query, lookupFailed {
                        Text(localized("Couldn’t find this channel.")).foregroundStyle(.secondary)
                    }
                } else if !savedCommunities.isEmpty {
                    Section {
                        ForEach(savedCommunities) { community in
                            Button { openSearchResult(community) } label: {
                                CommunityEntryLabel(community: community)
                            }
                            .accessibilityIdentifier("community-link-" + community.accountID)
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text(localized("Channels"))
                    }
                }
                if let joinFailure {
                    Section { Text(joinFailure).foregroundStyle(.secondary).accessibilityIdentifier("community-entry-error") }
                }
            }
            .listStyle(.insetGrouped)
            .disabled(state.phase == .connecting || opening)
            .navigationTitle(localized("Find Channels"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: continueAddress) {
                        InlineActionProgressLabel(localized("Join"), isRunning: opening)
                    }
                        .disabled(!canJoin)
                        .accessibilityIdentifier("community-entry-next")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: address) { _, value in address = String(value.filter { !$0.isNewline }.prefix(2048)) }
        }
        .onChange(of: state.sessionAuthorizationContextID) { if !opening { found = nil; dismiss() } }
        .onChange(of: state.personalPresentationScope) { if !opening { found = nil; dismiss() } }
        .task(id: state.sessionAuthorizationContextID) { await state.refreshSavedCommunities() }
        .refreshable {
            await state.refreshSavedCommunities()
            await find()
        }
        .task(id: "\(state.sessionAuthorizationContextID)-\(query)") { await find() }
    }

    private func continueAddress() {
        guard canJoin else { return }
        editingAddress = false
        if let foundInvitation { openInvitation(foundInvitation) }
        else if let found { openSearchResult(found) }
    }

    private func scannedDestination(_ destination: CommunityJoinDestination) {
        joinFailure = nil
        editingAddress = false
        switch destination {
        case .address(let origin): address = origin.absoluteString
        case .invitation(let invitation): openInvitation(invitation)
        }
    }

    private func openInvitation(_ invitation: GroupInvitationLink) {
        if let selectInvitation { selectInvitation(invitation) }
        else { state.openGroupInvitation(invitation.url) }
    }

    private func openSearchResult(_ community: AccountLink) {
        guard let origin = URL(string: community.origin) else { return }
        openSearchResult(AccountConnection(baseURL: origin, accountID: community.accountID, account: nil))
    }

    private func openSearchResult(_ target: AccountConnection) {
        guard !opening else { return }
        editingAddress = false
        opening = true
        joinFailure = nil
        Task {
            defer { opening = false }
            if let selectCommunity {
                do { try await selectCommunity(target) }
                catch is CancellationError {}
                catch { joinFailure = localized("Couldn’t open this channel. Try again.") }
                return
            }
            await state.openCommunity(target)
            if state.connection?.baseURL == target.baseURL, state.connection?.accountID == target.accountID,
               state.phase == .ready { dismiss() }
        }
    }

    private func find() async {
        resolvedQuery = nil
        found = nil
        foundInvitation = nil
        joinFailure = nil
        lookupFailed = false
        looking = false
        guard !query.isEmpty, let destination = try? CommunityJoinDestination.parse(query) else { return }
        let entered = query
        let context = state.sessionAuthorizationContextID
        do {
            try await Task.sleep(for: .milliseconds(600))
            try Task.checkCancellation()
            looking = true
            let target: String
            switch destination {
            case .invitation(let invitation):
                guard !Task.isCancelled, entered == query, context == state.sessionAuthorizationContextID else { return }
                foundInvitation = invitation; resolvedQuery = entered; looking = false
                return
            case .address(let origin): target = origin.absoluteString
            }
            let result = try await discovery.discover(target)
            guard !Task.isCancelled, entered == query, context == state.sessionAuthorizationContextID else { return }
            found = result
            resolvedQuery = entered
            looking = false
        } catch {
            guard !Task.isCancelled, entered == query, context == state.sessionAuthorizationContextID else { return }
            looking = false
            lookupFailed = true
            resolvedQuery = entered
        }
    }
}

struct CommunityParticipationAction: View {
    // UIKit may measure the toolbar in a separate host during a native pop.
    let state: AppState
    let accountPosts: Bool

    private var canSignIn: Bool {
        state.isCommunityContext && state.phase == .ready && !state.isAuthenticated &&
            !state.phoneVerificationRequired && !state.accountPresentationUnavailable
    }

    private var canCompose: Bool {
        if state.isCommunityContext || accountPosts { return state.canOpenCommunityPostEditor }
        return state.connection?.account != nil
    }

    var body: some View {
        let fence = state.presentationPublicationFence()
        if canSignIn {
            Button(localized("Sign in")) {
                guard state.canPublishPresentation(fence), canSignIn else { return }
                state.showsAuthentication = true
            }
            .accessibilityIdentifier("community-sign-in")
        } else if canCompose {
            Button {
                guard state.canPublishPresentation(fence), canCompose,
                      !state.phoneVerificationRequired, !state.accountPresentationUnavailable else { return }
                state.beginContentCreation(accountPosts: accountPosts)
            } label: {
                SwiftUI.Label(localized("Write a post"), systemImage: "square.and.pencil")
            }
            .keyboardShortcut("n", modifiers: .command)
            .accessibilityIdentifier("new-content")
        }
    }
}

// One display rule for the owned channel. Old creator placeholders and the
// exact automatic hostname spelling are not a chosen publishing identity.
func personalSiteName(_ name: String?) -> String? {
    guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          name != "Personal",
          name.range(of: #"\Aaccount-[0-9a-f]{24}\z"#, options: .regularExpression) == nil else { return nil }
    return name
}

@MainActor func personalSiteTitle(_ account: Account?, in state: AppState) -> String {
    let assignedAddress = !state.isCommunityContext && account?.id == state.connection?.accountID
        ? state.personalPresentation.myCardFacts(scope: state.personalPresentationScope).email?.address : nil
    if let chosenName = personalSiteName(account?.name) {
        if chosenName == assignedAddress, let address = BasstokContactAddress(chosenName) {
            return String(address.address.dropLast("@basstok.com".count))
        }
        return chosenName
    }
    if let address = assignedAddress {
        if let assigned = BasstokContactAddress(address) {
            return String(assigned.address.dropLast("@basstok.com".count))
        }
        return address
    }
    return localized("Your channel")
}

struct HomeView: View {
    @Binding var path: NavigationPath
    @Binding var expandedSelection: StoryDestination?
    var accountPosts = false
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var siteTitle: String {
        accountPosts ? personalSiteTitle(state.connection?.account, in: state) : state.connection?.account?.name ?? localized("News")
    }

    var body: some View {
        Group {
            if usesExpandedLayout {
                ExpandedHomeView(selection: $expandedSelection, accountPosts: accountPosts,
                    openSiteDetails: { path.append(PostsCollectionDestination.details) })
            } else {
                compactContent
            }
        }
        .task(id: state.sessionAuthorizationContextID) {
            if accountPosts && !state.hasLoadedCurrentContentFeed { await state.refresh(reportsRefreshFailure: true) }
        }
        .onChange(of: usesExpandedLayout) { _, isExpanded in
            guard !isExpanded, let expandedSelection else { return }
            path = NavigationPath()
            path.append(expandedSelection)
        }
        .onChange(of: path.isEmpty) { _, isEmpty in
            if !usesExpandedLayout, isEmpty { expandedSelection = nil }
        }
    }

    private var usesExpandedLayout: Bool {
        horizontalSizeClass == .regular
    }

    private var compactContent: some View {
            HomeFeed(
                selection: .constant(nil),
                open: { expandedSelection = $0; path.append($0) }, accountPosts: accountPosts,
                openSiteDetails: { path.append(PostsCollectionDestination.details) }
            )
            .navigationTitle(siteTitle)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if state.connection?.account != nil {
                    if !accountPosts, state.isCommunityContext { ToolbarItem(placement: .topBarTrailing) {
                        Button { state.showsAccount = true } label: {
                            SwiftUI.Label(localized("Info"), systemImage: "info.circle")
                        }
                        .accessibilityIdentifier("community-actions")
                    } }
                    if !state.labels.isEmpty { ToolbarItem(placement: .topBarTrailing) {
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
                    } }
                }
                ToolbarItem(placement: .primaryAction) {
                    CommunityParticipationAction(state: state, accountPosts: accountPosts)
                }
            }
    }

}

struct CommunityAccessPlaceholder: View {
    @Environment(AppState.self) private var state

    private var needsSignIn: Bool {
        state.isCommunityContext && !state.isAuthenticated && !state.accountPresentationUnavailable
    }

    var body: some View {
        ContentUnavailableView {
            SwiftUI.Label(localized(needsSignIn ? "Sign in to read posts" : "Posts unavailable"),
                systemImage: needsSignIn ? "person.crop.circle" : "person.2.slash")
        } description: {
            Text(localized(needsSignIn ? "Sign in to read posts and participate." :
                "Your access changed or this community is no longer available."))
        }
        .accessibilityIdentifier(needsSignIn ? "community-sign-in-required" : "community-unavailable")
    }
}

private struct TopicOverviewReadKey: Equatable {
    let id: String?
    let fence: AppState.PresentationPublicationFence
}

struct HomeFeed: View {
    @Binding var selection: StoryDestination?
    let open: (StoryDestination) -> Void
    var accountPosts = false
    var showsStorySidebar = false
    let openSiteDetails: () -> Void
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @State private var feedPlayback = PostFeedPlayback()

    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isChannel: Bool { state.isCommunityContext || accountPosts }


    private var showsSearch: Bool {
        state.connection?.account != nil && (!isChannel || !searchQuery.isEmpty ||
            state.hasLoadedCurrentContentFeed && (!state.currentContents.isEmpty || state.selectedLabelID != nil))
    }

    var body: some View {
        Group {
            if state.connection?.account == nil {
                CommunityAccessPlaceholder()
            } else if !searchQuery.isEmpty {
                SearchResults(query: searchQuery, selection: $selection, open: open)
            } else if isChannel {
                communityFeed
            } else if !state.hasLoadedCurrentContentFeed {
                ScrollView { CommunityFeedLoadingView().containerRelativeFrame(.vertical) }
                    .scrollBounceBehavior(.always, axes: .vertical)
            } else if state.currentContents.isEmpty {
                ScrollView { emptyHome.containerRelativeFrame(.vertical) }
                    .scrollBounceBehavior(.always, axes: .vertical)
            } else {
                List(selection: $selection) { postRows() }
                    .listStyle(.insetGrouped)
                    .tint(.primary)
                    .refreshable { await state.refresh(reportsRefreshFailure: true) }
            }
        }

        // Search keeps this community and its existing Engine-owned result window.
        .modifier(PostFeedPlaybackScope(playback: feedPlayback, enabled: searchQuery.isEmpty && selection == nil))
        .pullDownSearch(text: $query, enabled: showsSearch)
        .task(id: searchQuery) {
            guard state.connection?.account != nil else { return }
            await state.searchAfterTyping(searchQuery)
        }
        .onChange(of: state.sessionAuthorizationContextID) { query = "" }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { query = "" }
        }
        .task(id: TopicOverviewReadKey(id: state.selectedLabelID, fence: state.presentationPublicationFence())) {
            await state.refreshSelectedTopicOverview()
        }
    }

    private var emptyHome: some View {
        EmptyCollectionView(title: localized("No posts yet"), systemImage: "text.rectangle")
    }

    private var communityFeed: some View {
        let empty = state.hasLoadedCurrentContentFeed && state.currentContents.isEmpty
        let updates = state.activity.items.filter { $0.kind == .contentComment && $0.contentID != nil }
        let showsActivity = state.isAuthenticated && (!updates.isEmpty || state.activity.page?.nextOffset != nil)
        let centersEmptyState = empty && state.selectedLabelID == nil && !showsActivity
        return List(selection: $selection) {
            if let detail = state.selectedTopicDetail, let overview = detail.overview {
                VStack(alignment: .leading, spacing: 12) {
                    if let topic = state.selectedLabel { Text(topic.name).font(.title2.bold()).accessibilityAddTraits(.isHeader) }
                    NewsMarkdownBody(source: overview.body, baseURL: state.connection?.baseURL, mediaLinks: detail.mediaLinks)
                    if let date = overview.updatedAt.basstokDate {
                        Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .listRowSeparator(.hidden)
            }
            if !state.hasLoadedCurrentContentFeed {
                CommunityFeedLoadingView().listRowBackground(Color.clear)
            } else if empty {
                if state.selectedLabelID != nil {
                    emptyTopic.listRowBackground(Color.clear)
                } else if showsActivity {
                    emptyHome.listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            } else { postRows(editorial: true) }
            if showsActivity { communityActivity(updates) }
        }
        .listStyle(.plain).background(Color(uiColor: .systemBackground))
        .overlay {
            if centersEmptyState { emptyHome.allowsHitTesting(false) }
        }
        .refreshable {
            await state.refresh(reportsRefreshFailure: true)
            await state.refreshSelectedTopicOverview()
        }
        .toolbar {
            if accountPosts, state.connection?.account != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(localized("Channel Details"), systemImage: "info.circle", action: openSiteDetails)
                    } label: { MoreActionsLabel() }
                    .accessibilityIdentifier("home-actions")
                }
            }
        }
    }


    // This is a preview of the current Member's existing Activity, never a second
    // feed. Mounting it does not mark anything read or scan older notification pages.
    private func communityActivity(_ updates: [BasstokNotification]) -> some View {
        Section {
            ForEach(updates.prefix(3)) { notification in
                Button {
                    guard let contentID = notification.contentID else { return }
                    open(StoryDestination(contentID: contentID, commentID: notification.commentID))
                    Task { await state.openNotification(notification) }
                } label: {
                    NotificationRow(notification: notification)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("community-activity-\(notification.id)")
            }
        } header: {
            HStack {
                Text(localized("Activity"))
                Spacer()
                if updates.count > 3 || state.activity.page?.nextOffset != nil {
                    Button {
                        state.cancelActivityPushNavigation()
                        state.selectedTab = .activity
                    } label: {
                        Text(localized("See All"))
                            .font(.subheadline)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("community-activity-see-all")
                }
            }
            .textCase(nil)
        }
    }

    private var emptyTopic: some View {
        ContentUnavailableView {
            SwiftUI.Label(localized("No posts with this label"), systemImage: "text.bubble")
        } description: {
            Text(localized("Choose another label or view all posts."))
        } actions: {
            Button(localized("Show all posts")) { Task { await state.selectLabel(nil) } }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("empty-home-all-posts")
        }
    }

    @ViewBuilder private func postRows(editorial: Bool = false) -> some View {
        let rows = state.currentContents
        if editorial, !showsStorySidebar, !dynamicTypeSize.isAccessibilitySize,
           let range = NewsStoryHighlights.range(in: rows, compatible: NewsStoryHighlights.isCompatible) {
            verticalPostRows(rows[..<range.lowerBound], editorial: true)
            Section {
                NewsStoryShelf(rows: rows[range]) { content in
                    postRow(content, editorial: true)
                }
                .id(state.selectedLabelID)
                .listRowSeparator(.hidden)
                .task {
                    // Keep the ordinary continuation at the last vertical row,
                    // even when that row now contains the end of this page.
                    if range.upperBound == rows.count, rows.last?.id == state.currentContents.last?.id {
                        await state.loadMoreContents()
                    }
                }
            } header: {
                Text(localized("Highlights"))
            }
            verticalPostRows(rows[range.upperBound...], editorial: true)
        } else {
            verticalPostRows(rows[...], editorial: editorial)
        }
    }

    private func verticalPostRows(_ rows: ArraySlice<StorySummary>, editorial: Bool) -> some View {
        ForEach(rows) { content in
            postRow(content, editorial: editorial)
                .tag(StoryDestination(contentID: content.id, commentID: nil))
                .task {
                    if content.id == state.currentContents.last?.id { await state.loadMoreContents() }
                }
        }
    }

    private func postRow(_ content: StorySummary, editorial: Bool) -> some View {
        let destination = StoryDestination(contentID: content.id, commentID: nil)
        let style: ContentRow.Style
        if !editorial {
            style = .standard
        } else if showsStorySidebar {
            style = .channelSidebar
        } else {
            style = content.id == state.currentContents.first?.id ? .channelLead : .channelSecondary
        }
        return ContentRow(content: content, style: style, identifier: "content-\(content.id)") { open(destination) }
            .tint(.primary)
    }
}

// One presentation of the existing
// authorized order, not a separate selection or another feed. Keep the lead
// outside the group if any subsequent compatible run qualifies.
enum NewsStoryHighlights {
    static func isCompatible(_ story: StorySummary) -> Bool {
        // The ordinary vertical feed owns video visibility and playback.
        story.leadMedia.map { $0.mediaType.hasPrefix("image/") } ?? true
    }

    static func range<Row>(in rows: [Row], compatible: (Row) -> Bool) -> Range<Int>? {
        guard rows.count >= 3 else { return nil }
        func firstRun(startingAt first: Int) -> Range<Int>? {
            var start = first
            for index in first..<rows.count {
                if !compatible(rows[index]) {
                    if index - start >= 3 { return start..<index }
                    start = index + 1
                } else if index - start == 3 {
                    return start..<(index + 1)
                }
            }
            return rows.count - start >= 3 ? start..<rows.count : nil
        }
        return firstRun(startingAt: 1) ?? firstRun(startingAt: 0)
    }
}

// Standard SwiftUI scroll paging; the bounded shelf uses the same cards and
// natural maximum card height. No gesture interception or new media owner.
struct NewsStoryShelf<Row: Identifiable, Card: View>: View {
    let rows: ArraySlice<Row>
    @ViewBuilder var card: (Row) -> Card

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(rows) { row in
                    card(row).containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.visible)
        .accessibilityIdentifier("news-highlights")
        .id(rows.map(\.id))
    }
}

// Missing feed data is not a successful empty response. Keep this distinction
// through entry, topic changes, failure and the expanded reader placeholder.
struct CommunityFeedLoadingView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.isRefreshing {
            if let account = state.connection?.account {
                HStack(spacing: 12) {
                    AccountCommunityImage(account: account, size: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: state.isCommunityContext ? account.name : personalSiteTitle(account, in: state))
                            .font(.headline)
                        if let topic = state.selectedLabel { Text(topic.name).foregroundStyle(.secondary) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("community-posts-source")
            }
        } else {
            ContentUnavailableView {
                SwiftUI.Label(localized("Couldn’t load posts"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(localized("Check your connection and try again."))
            } actions: {
                Button(localized("Try Again")) { Task { await state.refresh(reportsRefreshFailure: true) } }
                    .accessibilityIdentifier("community-posts-retry")
            }
        }
    }
}

// Native Home and collected
// Posts share this presentation; source identity and exact navigation stay local.
struct ContentRow: View {
    enum Style {
        case standard, todayCard, channelLead, channelSecondary, channelSidebar
    }

    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var thumbnailWidth = 88.0
    let content: StorySummary
    var source: PostsNativeSource? = nil
    var usesTodayPresentation = false
    var style: Style = .standard
    var compactLeadPhoto = false
    let identifier: String
    let open: () -> Void
    @State private var expanded = false

    private var usesNewsCard: Bool { style == .todayCard }
    private var isChannel: Bool { style == .channelLead || style == .channelSecondary || style == .channelSidebar }
    private var usesThumbnail: Bool {
        (style == .channelSecondary || style == .channelSidebar || (usesNewsCard && compactLeadPhoto)) &&
            !dynamicTypeSize.isAccessibilitySize &&
            content.leadMedia?.mediaType.hasPrefix("image/") == true
    }

    // A row is a navigation target,
    // so reuse the body parser's readable text without making excerpt links active.
    private var excerpt: String {
        String(newsMarkdown(content.excerpt, baseURL: nil).characters)
    }

    private var inlineDestination: StoryDestination? {
        guard let source, !source.readContext.isMembership else { return nil }
        return .init(contentID: content.id, commentID: nil, readContext: source.readContext)
    }

    private var sourceName: String {
        if let source {
            if !state.isCommunityContext, source.readContext.isMembership,
               source.connection.accountID == state.connection?.accountID,
               source.connection.baseURL == state.connection?.baseURL {
                return personalSiteName(source.name) ?? personalSiteTitle(state.connection?.account, in: state)
            }
            return source.name
        }
        return state.isCommunityContext ? state.connection?.account?.name ?? localized("News")
            : personalSiteTitle(state.connection?.account, in: state)
    }


    // News supplies the complete reading hierarchy. Actual media leads; the
    // source, headline, excerpt and byline stay together in one native section.
    var body: some View {
        Group {
            if isChannel {
                channelRow
            } else {
                standardRow
            }
        }
        .environment(\.contentReadContext, source?.readContext ?? .membership)
        .environment(\.assetOwnerAccountID, source?.connection.accountID)
        .task(id: expanded ? inlineDestination : nil) {
            if expanded, let destination = inlineDestination {
                state.seedContentSummary(content, for: destination)
                await state.loadContent(destination)
            }
        }
    }

    private var standardRow: some View {
        VStack(alignment: .leading, spacing: usesNewsCard ? 0 : 12) {
            if !usesThumbnail { leadMedia }
            VStack(alignment: .leading, spacing: usesNewsCard ? 8 : 12) {
                Button(action: openPost) {
                    HStack(spacing: 8) {
                        sourceMark
                        Text(verbatim: sourceName)
                            .font(usesNewsCard ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier(identifier)

                if usesThumbnail, showsLeadMedia {
                    HStack(alignment: .top, spacing: 16) {
                        storyButton
                        leadMedia.frame(width: thumbnailWidth)
                    }
                } else {
                    storyButton
                }
                inlineDisclosure
            }
            .padding(usesNewsCard ? 14 : 0)
        }
        .padding(.vertical, usesNewsCard ? 0 : 8)
    }

    private var channelRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            if usesThumbnail, showsLeadMedia {
                HStack(alignment: .top, spacing: 16) {
                    channelStoryButton
                    leadMedia.frame(width: thumbnailWidth)
                }
            } else {
                if style != .channelSidebar { leadMedia }
                channelStoryButton
            }
            inlineDisclosure
        }
        .padding(.vertical, style == .channelLead ? 18 : 8)
    }

    private var channelStoryButton: some View {
        storyButton.accessibilityIdentifier(identifier)
    }

    private var storyButton: some View {
        Button(action: openPost) {
            VStack(alignment: .leading, spacing: 8) {
                if style == .channelLead, !topicNames.isEmpty {
                    topicNamesText.fontWeight(.semibold).foregroundStyle(.secondary)
                }
                NewsStoryHeading(title: contentHeading(title: content.title, body: content.excerpt),
                    excerpt: !expanded && !content.title.isEmpty ? excerpt : nil,
                    identifier: "content-title-\(content.id)", excerptIdentifier: "content-excerpt-\(content.id)",
                    newsWeight: usesNewsCard || isChannel, headlineFont: channelHeadlineFont,
                    excerptLineLimit: style == .channelSecondary || style == .channelSidebar ? 2 : 3)
                metadata
            }
            .frame(maxWidth: .infinity, minHeight: isChannel ? 44 : nil, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var channelHeadlineFont: Font? {
        switch style {
        case .channelLead: .system(.largeTitle, weight: .bold)
        case .channelSecondary: .system(.title3, weight: .semibold)
        case .channelSidebar: .headline
        case .standard, .todayCard: nil
        }
    }

    @ViewBuilder private var leadMedia: some View {
        if showsLeadMedia, let media = content.leadMedia, let connection = source?.connection ?? state.connection {
            ContentLeadMediaPreview(media: media, contentID: content.id, source: connection,
                readContext: source?.readContext ?? .membership,
                cropsPhotoPreview: usesTodayPresentation || isChannel,
                photoPreviewAspectRatio: usesThumbnail ? 1 : (usesNewsCard ? 4.0 / 3.0 : 3.0 / 2.0),
                roundsCorners: !usesNewsCard || usesThumbnail, open: openPost)
        }
    }

    @ViewBuilder private var inlineDisclosure: some View {
        if let destination = inlineDestination {
            DisclosureGroup(isExpanded: $expanded) {
                articleBody(destination).padding(.top, 8)
                    .modifier(StoryDetailReader(destination: destination))
            } label: {
                Text(localized(expanded ? "Show less" : "Read more"))
                    .accessibilityIdentifier("content-expand-\(content.id)")
            }
        }
    }

    @ViewBuilder private func articleBody(_ destination: StoryDestination) -> some View {
        if let article = state.contentDetails[destination.contentResource]?.data?.content {
            StoryArticleMedia(story: article, attachmentsFirst: false, linkedMedia: false,
                textIdentifier: "content-inline-body-\(content.id)")
        } else if state.contentDetails[destination.contentResource]?.isUnavailable == true {
            Button(localized("Try Again")) { Task { await state.loadContent(destination) } }
        } else {
            NewsMarkdownBody(source: content.excerpt,
                baseURL: destination.readContext.origin(membership: state.connection?.baseURL),
                mediaLinks: [], textIdentifier: "content-inline-preview-\(content.id)")
        }
    }

    private var showsLeadMedia: Bool {
        guard expanded else { return true }
        guard let destination = inlineDestination else { return false }
        let detail = state.contentDetails[destination.contentResource]
        return detail?.isUnavailable != true && detail?.data == nil
    }

    private func openPost() {
        // A collected membership row may need a source switch first. The
        // switch handoff seeds that target; never put its ID in this Account.
        if source == nil || source?.readContext.isMembership == false ||
            (source?.connection.accountID == state.connection?.accountID &&
             source?.connection.baseURL == state.connection?.baseURL) {
            state.seedContentSummary(content, for: .init(contentID: content.id, commentID: nil,
                readContext: source?.readContext ?? .membership))
        }
        open()
    }

    @ViewBuilder private var sourceMark: some View {
        if source?.readContext.publicSource != nil {
            BasstokBrandAvatar(size: 24)
        } else if let source {
            if let account = state.connection?.account,
               source.connection.accountID == account.id, source.connection.baseURL == state.connection?.baseURL,
               source.channel.picture?.id == account.pictureAssetID, source.channel.name == account.name {
                AccountCommunityImage(account: account, size: 24)
            } else {
                AvatarView(name: source.channel.name, identity: source.id, size: 24, shape: .roundedSquare, fallback: .forum)
            }
        } else if let account = state.connection?.account {
            AccountCommunityImage(account: account, size: 24)
        }
    }

    @ViewBuilder private var metadata: some View {
        if content.authorship.hasAuthor {
            HStack(spacing: 6) {
                Text(verbatim: state.displayName(for: content.authorship))
                if let date = content.createdAt?.basstokDate {
                    if usesTodayPresentation {
                        if !Calendar.current.isDateInToday(date) {
                            Text(date.basstokRelativeText).accessibilityIdentifier("content-date-\(content.id)")
                        }
                    } else { Text(date, style: .date) }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        if style != .channelLead, !topicNames.isEmpty {
            topicNamesText.foregroundStyle(.secondary)
        }
        if content.commentCount > 0 || content.engagement.views > 0 {
            HStack(spacing: 12) {
                if content.commentCount > 0 {
                    SwiftUI.Label(localized(content.commentCount == 1 ? "1 reply" : "{0} replies", content.commentCount),
                        systemImage: "bubble.left")
                        .accessibilityIdentifier("content-replies-\(content.id)")
                }
                if content.engagement.views > 0 {
                    SwiftUI.Label("\(content.engagement.views)", systemImage: "eye")
                        .accessibilityLabel(localized("Views: {0}", content.engagement.views))
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var topicNamesText: Text {
        Text(topicNames.joined(separator: " · ")).font(.caption)
    }

    private var topicNames: [String] {
        if let source, !source.readContext.isMembership || source.connection.accountID != state.connection?.accountID || source.connection.baseURL != state.connection?.baseURL { return [] }
        return content.labels.compactMap { reference in state.labels.first { $0.id == reference.id }?.name }
    }
}

// Photos supplies the feed hierarchy; public AVKit supplies actual video.
// Open and sound are sibling controls, so muting cannot open the Content.
private struct ContentLeadMediaPreview: View {
    @Environment(AppState.self) private var state
    @Environment(\.postFeedPlayback) private var playback
    @Environment(\.postVideoMaximumHeight) private var maximumVideoHeight
    let media: StoryLeadMedia
    let contentID: String
    let source: AccountConnection
    var readContext: StoryReadContext = .membership
    var cropsPhotoPreview = false
    var photoPreviewAspectRatio: CGFloat = 3.0 / 2.0
    var roundsCorners = true
    let open: () -> Void
    private var video: PostVideoTarget { .init(source: source, readContext: readContext, contentID: contentID, media: media) }
    private var isVideo: Bool { media.mediaType.hasPrefix("video/") }
    private var widePhoto: Bool { cropsPhotoPreview && media.mediaType.hasPrefix("image/") }
    private var current: AssetPlaybackController? { playback?.player(for: video) }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Button(action: open) {
                ZStack {
                    poster
                    if let current {
                        NativeVideoPreview(playback: current, showsControls: false)
                            .aspectRatio(videoAspectRatio, contentMode: .fit).allowsHitTesting(false)
                    } else if isVideo {
                        Image(systemName: "play.circle.fill").font(.largeTitle)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                    }
                }.frame(maxWidth: .infinity, maxHeight: widePhoto ? nil : isVideo ? maximumVideoHeight : 320)
                    .clipShape(RoundedRectangle(cornerRadius: roundsCorners ? 12 : 0))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(localized(isVideo ? "Open video" : "Open photo"))
            .accessibilityValue(current?.timeControlStatus == .playing
                ? localized(current?.isMuted == true ? "Playing, muted" : "Playing, sound on") : localized(isVideo ? "Video paused" : state.postMediaPreview(media, contentID: contentID, source: source, readContext: readContext) != nil ? "Photo" : "Photo preview"))
            .accessibilityIdentifier("content-media-\(contentID)")
            if current != nil, let playback {
                Button { Task { await playback.setMuted(!playback.muted) } } label: {
                    Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.body).frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain).padding(8)
                .disabled(playback.soundOpening)
                .accessibilityLabel(localized(playback.muted ? "Unmute" : "Mute"))
                .accessibilityValue(localized(playback.muted ? "Muted" : "Sound on"))
                .accessibilityIdentifier("content-media-sound-\(contentID)")
            }
        }
        .background {
            if isVideo {
                GeometryReader { proxy in
                    Color.clear.preference(key: PostVideoPreference.self,
                        value: [.init(target: video, frame: proxy.frame(in: .global))])
                }
            }
        }
        .onChange(of: state.assetMetadata(media.asset.id, ownerAccountID: source.accountID, readContext: readContext)) { _, metadata in
            if metadata == nil, playback?.target?.id == video.id { playback?.pause() }
        }
        // List mounts only its nearby rows. Its ordinary task lifecycle also
        // starts reads for a newly published row when returning from its reader;
        // a scroll-visibility transition is not guaranteed on that return.
        .task(id: AssetReadIdentity(publication: state.presentationPublicationFence(),
            locator: state.assetKey(media.asset.id, ownerAccountID: source.accountID, readContext: readContext), invalidation: state.assetReadRevision)) {
            await state.loadPostMediaPreview(media, contentID: contentID, source: source, readContext: readContext)
        }
    }
    private var videoAspectRatio: CGFloat {
        if let ratio = current?.videoAspectRatio { return ratio }
        if let image = state.postMediaPreview(media, contentID: contentID, source: source, readContext: readContext),
           image.height > 0 { return CGFloat(image.width) / CGFloat(image.height) }
        return 1
    }
    @ViewBuilder private var poster: some View {
        if let image = state.postMediaPreview(media, contentID: contentID, source: source, readContext: readContext) {
            if widePhoto {

                // The inspected News primary card uses a 4:3 preview. The reading
                // destination continues to open the original authorized Asset.
                Rectangle().fill(.clear).aspectRatio(photoPreviewAspectRatio, contentMode: .fit)
                    .overlay {
                        Image(image, scale: 1, label: Text(localized("Photo")))
                            .resizable().scaledToFill()
                            .accessibilityIdentifier("content-media-image-\(contentID)")
                    }
                    .clipped()
            } else {
                Image(image, scale: 1, label: Text(localized(isVideo ? "Video" : "Photo")))
                    .resizable().scaledToFit().accessibilityIdentifier("content-media-image-\(contentID)")
            }
        } else {
            Rectangle().fill(.quaternary)
                .overlay { Image(systemName: isVideo ? "video" : "photo").foregroundStyle(.secondary) }
                .aspectRatio(widePhoto ? photoPreviewAspectRatio : 4.0 / 3.0, contentMode: .fit)
        }
    }
}

// One transient selection and
// sound choice belong to the entire scrolling feed, never to an item.
struct PostVideoTarget: Equatable, Sendable {
    let source: AccountConnection
    var readContext: StoryReadContext = .membership
    let contentID: String
    let media: StoryLeadMedia
    var id: String { source.baseURL.absoluteString + ":" + source.accountID + (readContext.isMembership ? ":member:" : ":public:") + contentID + ":" + media.asset.id }
}
struct PostVideoCandidate: Equatable, Sendable { let target: PostVideoTarget; let frame: CGRect }
private struct PostVideoPreference: PreferenceKey {
    static let defaultValue: [PostVideoCandidate] = []
    static func reduce(value: inout [PostVideoCandidate], nextValue: () -> [PostVideoCandidate]) { value += nextValue() }
}
extension EnvironmentValues {
    @Entry var postFeedPlayback: PostFeedPlayback? = nil
    @Entry var postVideoMaximumHeight: CGFloat? = nil
}

@MainActor @Observable
final class PostFeedPlayback {
    private(set) var muted = true
    private(set) var target: PostVideoTarget?
    private(set) var controller: AssetPlaybackController?
    @ObservationIgnored private var desired: PostVideoTarget?
    @ObservationIgnored private var failedTargetID: String?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var mediaLease: MediaOwnership.Lease?
    private(set) var soundOpening = false

    func player(for item: PostVideoTarget) -> AssetPlaybackController? {
        target?.id == item.id && controller?.failed == false ? controller : nil
    }
    func select(_ next: PostVideoTarget?, state: AppState) {
        guard desired?.id != next?.id else { return }
        desired = next
        failedTargetID = nil
        preparation?.cancel()
        releasePlayer()
        if next == nil { releaseSound() }
        prepare(in: state)
    }
    private func prepare(in state: AppState) {
        guard controller == nil, preparation == nil, let selected = desired, failedTargetID != selected.id,
              MediaOwnership.shared.owner == nil || MediaOwnership.shared.owner == mediaLease else { return }
        preparation = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                preparation = nil
                // A native pop/return may select the same video before its
                // cancelled preparation drains. Reconcile that current desire
                // too; the controller/failed-target guards prevent retries of
                // completed playback or an actual preparation failure.
                prepare(in: state)
            }
            do {
                let prepared = try await state.postVideoPlayback(selected.media, source: selected.source, readContext: selected.readContext)
                guard !Task.isCancelled, desired?.id == selected.id else { prepared.stop(); return }
                controller = prepared; target = selected
                prepared.player.isMuted = true
                prepared.repeatsVideo = true
                prepared.player.audiovisualBackgroundPlaybackPolicy = .pauses
                prepared.player.preventsDisplaySleepDuringVideoPlayback = false
                try await admitPlayback()
                if !muted { try await configureSound(muted: false) }
                guard !Task.isCancelled, desired?.id == selected.id,
                      MediaOwnership.shared.owner == nil || MediaOwnership.shared.owner == mediaLease else { throw CancellationError() }
                prepared.player.isMuted = muted
                prepared.player.play()
            } catch {
                if !Task.isCancelled, desired?.id == selected.id { failedTargetID = selected.id }
                releasePlayer(); releaseSound()
            }
        }
    }
    func setMuted(_ value: Bool) async {
        guard let controller, let admitted = mediaLease, !soundOpening else { return }
        soundOpening = true
        muted = value // The choice belongs to this feed even if focus moves while audio configures.
        defer { soundOpening = false }
        if value { controller.player.isMuted = true }
        do {
            try await configureSound(muted: value)
            guard mediaLease == admitted, MediaOwnership.shared.owner == admitted else { return }
            self.controller?.player.isMuted = value
        } catch { pause() }
    }
    private func admitPlayback() async throws {
        if let mediaLease, MediaOwnership.shared.owner == mediaLease { return }
        let acquired = try MediaOwnership.shared.acquireLocalAudio(interruptible: true) { [weak self] in self?.pause() }
        mediaLease = acquired
        try await MediaOwnership.shared.activateLocalAudio(for: acquired, activate: {
            // Ambient mixes with other music; muted autoplay never activates
            // audio. The preemptible lease still yields synchronously to a call
            // or a deliberate local recording/playback operation.
            try AVAudioSession.sharedInstance().setCategory(.ambient)
        }, deactivate: {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }, cleanupFailed: {})
    }
    private func configureSound(muted: Bool) async throws {
        guard let mediaLease else { throw CancellationError() }
        try await MediaOwnership.shared.reconfigureLocalAudio(for: mediaLease) {
            let session = AVAudioSession.sharedInstance()
            if muted {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                try session.setCategory(.ambient)
            } else {
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
            }
        }
    }
    func reconcileAudio(state: AppState) {
        if let owner = MediaOwnership.shared.owner, owner != mediaLease { pause() }
        else { prepare(in: state) }
    }
    func pause() {
        desired = nil; preparation?.cancel(); releasePlayer(); releaseSound()
    }
    private func releasePlayer() {
        controller?.stop(); controller = nil; target = nil
    }
    private func releaseSound() {
        guard let lease = mediaLease else { return }
        mediaLease = nil
        MediaOwnership.shared.releaseLocalAudio(lease)
    }
    isolated deinit { preparation?.cancel(); controller?.stop(); if let mediaLease { MediaOwnership.shared.releaseLocalAudio(mediaLease) } }
}

struct PostFeedPlaybackScope: ViewModifier {
    let playback: PostFeedPlayback
    var enabled = true
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var showing = false
    @State private var viewport = CGRect.zero
    @State private var candidates: [PostVideoCandidate] = []
    private var active: Bool {
        showing && enabled && scenePhase == .active && state.isAuthenticated && !state.phoneVerificationRequired &&
            !state.accountPresentationUnavailable && !state.communityPostComposer.isPresented && !state.showsAccount && !state.showsAuthentication
    }
    func body(content: Self.Content) -> some View {
        content
            .environment(\.postFeedPlayback, playback)
            .environment(\.postVideoMaximumHeight, viewport.height > 0 ? viewport.height : nil)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewport = $0; focus() }
            .onPreferenceChange(PostVideoPreference.self) { candidates = $0; focus() }
            .onAppear { showing = true; focus() }
            .onDisappear { showing = false; playback.pause() }
            .onChange(of: active) { focus() }
            .onChange(of: state.presentationPublicationFence()) { playback.pause() }
            .onChange(of: state.personalPresentationScope) { playback.pause() }
            .onChange(of: MediaOwnership.shared.generation) { playback.reconcileAudio(state: state); focus() }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in playback.pause() }
    }
    private func focus() {
        guard active, MediaOwnership.shared.owner == nil || MediaOwnership.shared.owner?.kind == .localAudio else { playback.pause(); return }
        let selected = candidates.filter {
            !$0.frame.isEmpty && $0.frame.intersection(viewport).height >= $0.frame.height / 2
        }.min {
            let left = abs($0.frame.midY - viewport.midY), right = abs($1.frame.midY - viewport.midY)
            return left == right ? $0.target.id < $1.target.id : left < right
        }
        playback.select(selected?.target, state: state)
    }
}


// Presentation only. Native Content and source-qualified discussion authoring
// keep their own drafts, limits, permissions and publication operations.
struct PostDestinationFields<Recipient: View, Sender: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let recipient: Recipient
    let sender: Sender

    init(@ViewBuilder recipient: () -> Recipient, @ViewBuilder sender: () -> Sender) {
        self.recipient = recipient(); self.sender = sender()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                Text(localized("To:")).foregroundStyle(.secondary)
                recipient
                Divider()
                Text(localized("From:")).foregroundStyle(.secondary)
                sender
                Divider()
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(localized("To:")).foregroundStyle(.secondary)
                    recipient
                    Spacer(minLength: 0)
                }
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(localized("From:")).foregroundStyle(.secondary)
                    sender
                    Spacer(minLength: 0)
                }
                Divider()
            }
        }
    }
}

struct PostTextInput: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var text: String
    let focused: FocusState<Bool>.Binding
    let editable: Bool
    let accessibilityID: String
    var prompt = "Write a post…"
    var reservesWritingSpace = true

    var body: some View {
        TextField(localized(prompt), text: $text, axis: .vertical)
            // Keep enlarged text within the keyboard's remaining viewport.
            // Further editing scrolls in the same field without limiting text.
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 1 ... 4 :
                       (reservesWritingSpace ? 8 ... 24 : 1 ... 24))
            .focused(focused)
            .accessibilityIdentifier(accessibilityID)
            .disabled(!editable)
    }
}


struct ContentComposerView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var title = ""
    @State private var showsTitle = false
    @State private var showsOptions = false
    @State private var bodyText = ""
    @State private var attachments: [UploadAttachment] = []
    @State private var photoEditing = MediaLibraryEditing()
    @State private var showsFileImporter = false
    @State private var capture: AttachmentCapture?
    @State private var isPublishing = false
    @State private var isClosing = false
    @State private var isPreparingFile = false
    @State private var showsCloseChoices = false
    @State private var editorAdmission: CommunityPostComposer.Admission?
    @State private var editorScope: PersonalPresentation.Scope?
    @State private var editorRetired = false
    @FocusState private var isEditing: Bool
    @FocusState private var isEditingTitle: Bool
    @State private var selectedLabelIDs: Set<String> = []
    @State private var audience: SystemLabel?
    let initialLabelID: String?
    let didPublish: (StoryDestination) -> Void

    var body: some View {
        NavigationStack {
            // Notes-style writing canvas. Unlike a note, a Basstok post stays
            // unsent until Publish; audience/topics remain local draft options.
            ChatKeyboardViewport {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !isOwnPersonalChannel, let account = state.connection?.account {
                            // Mail-style recipient and sending identity stay beside
                            // the writing canvas and the deliberate Publish action.
                            PostDestinationFields {
                                Text(state.isCommunityContext ? editorAdmission?.source.account?.name ?? account.name
                                    : personalSiteTitle(editorAdmission?.source.account ?? account, in: state))
                                    .accessibilityIdentifier("content-community")
                            } sender: {
                                Text(editorAdmission?.memberName ?? state.member?.displayName ?? localized("You"))
                                    .accessibilityIdentifier("content-sending-member")
                            }
                        }
                        if !isOwnPersonalChannel {
                            Text(localized(postAudienceDescription))
                                .font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("content-audience-description")
                        }
                        if !attachmentsAvailable {
                            SwiftUI.Label(localized("An attachment is unavailable. Discard this draft to start again."), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary).accessibilityIdentifier("content-draft-attachment-unavailable")
                        }
                        if showsTitle {
                            TextField(localized("Title (optional)"), text: $title, axis: .vertical)
                                .font(.title.bold())
                                .focused($isEditingTitle)
                                .accessibilityIdentifier("content-title")
                                .disabled(!attachmentsAvailable)
                        }
                        PostTextInput(text: $bodyText, focused: $isEditing,
                                      editable: attachmentsAvailable, accessibilityID: "content-body",
                                      prompt: attachments.isEmpty ? "Write a post…" : "Add a caption… (optional)",
                                      reservesWritingSpace: attachments.isEmpty)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        ForEach(attachments) { attachment in
                            HStack {
                                AttachmentDraftPreview(attachment: attachment) {
                                    guard editorIsCurrent, attachmentsAvailable, !isPublishing,
                                          attachments.contains(attachment) else { return }
                                    photoEditing.edit(attachment, state: state) {
                                        editorIsCurrent && attachmentsAvailable && !isPublishing &&
                                            !wasSubmitted && attachments.contains(attachment)
                                    }
                                }
                                Spacer()
                                Button(localized("Remove attachment"), systemImage: "xmark.circle.fill") {
                                    if let index = attachments.firstIndex(where: { $0.id == attachment.id }) {
                                        removeAttachments(at: IndexSet(integer: index))
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .disabled(!attachmentsAvailable)
                            }
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 24).readableColumn()
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("content-composer-scroll")
                .overlay {
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .navigationTitle(localized("New post"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !showsOptions {
                    ToolbarItemGroup(placement: .keyboard) {
                        titleAction
                        Spacer()
                        photoAction.labelStyle(.iconOnly)
                        attachmentAction.labelStyle(.iconOnly)
                        Spacer()
                        Button(localized("Done")) { stopEditing() }
                            .accessibilityIdentifier("dismiss-keyboard")
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized(wasSubmitted ? "Close" : "Cancel"), systemImage: "xmark") { close() }
                            .labelStyle(.iconOnly)
                            .disabled(isPublishing || isClosing)
                            .accessibilityIdentifier("close-content-composer")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(localized("Publish"), systemImage: "arrow.up") { publish() }
                            .labelStyle(.iconOnly)
                            .fontWeight(.semibold)
                            .disabled(!canPublish)
                            .keyboardShortcut(.return, modifiers: .command)
                            .accessibilityIdentifier("publish-content")
                    }
                }
            }
            .toolbar {
                if !showsOptions {
                    ToolbarItemGroup(placement: .bottomBar) {
                        photoAction
                        attachmentAction
                        Spacer()
                        titleAction
                        Spacer()
                        Button(localized("Post options"), systemImage: "ellipsis.circle") {
                            stopEditing()
                            showsOptions = true
                        }
                        .disabled(isPublishing || !attachmentsAvailable)
                        .accessibilityIdentifier("content-options")
                    }
                }
            }
            .navigationDestination(isPresented: $showsOptions) {
                Form {
                    if !state.labels.isEmpty {
                        Section(localized("Topics")) {
                            Menu {
                                ForEach(state.labels) { label in
                                    Button {
                                        if selectedLabelIDs.contains(label.id) {
                                            selectedLabelIDs.remove(label.id)
                                        } else {
                                            selectedLabelIDs.insert(label.id)
                                        }
                                    } label: {
                                        if selectedLabelIDs.contains(label.id) {
                                            SwiftUI.Label(label.name, systemImage: "checkmark")
                                        } else {
                                            Text(label.name)
                                        }
                                    }
                                }
                            } label: {
                                SwiftUI.Label(topicSummary, systemImage: "tag")
                            }
                            .accessibilityLabel(localized("Topics, {0}", topicSummary))
                        }
                    }

                    Section {
                        Picker(selection: $audience) {
                            AudienceName(name: localized(defaultAudienceName), color: .secondary)
                                .tag(nil as SystemLabel?)
                            AudienceName(name: localized("Members"), color: .indigo)
                                .tag(SystemLabel.membersOnly as SystemLabel?)
                            AudienceName(name: localized("Supporters and team"), color: .orange)
                                .tag(SystemLabel.supportersOnly as SystemLabel?)
                            AudienceName(name: localized("Team"), color: .teal)
                                .tag(SystemLabel.teamOnly as SystemLabel?)
                        } label: {
                            if dynamicTypeSize.isAccessibilitySize {
                                Text(localized("Audience"))
                            } else {
                                SwiftUI.Label(localized("Audience"), systemImage: "person.2")
                            }
                        }
                        .pickerStyle(.navigationLink)
                        .accessibilityIdentifier("content-audience")
                    } footer: {
                        Text(localized(postAudienceDescription))
                            .accessibilityIdentifier("content-options-audience-description")
                    }
                }
                .navigationTitle(localized("Post options"))
                .navigationBarTitleDisplayMode(.inline)
                .accessibilityIdentifier("content-options-screen")
            }
            .fileImporter(
                isPresented: $showsFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                guard case let .success(urls) = result, let url = urls.first else { return }
                if photoEditing.selectFile(url, state: state) { return }
                let admission = editorAdmission
                isPreparingFile = true
                Task { await addFile(url, admission: admission); isPreparingFile = false }
            }
            .sheet(item: $capture) { kind in
                AttachmentCaptureSheet(kind: kind, scope: .contentCreation) { appendAttachment($0) }
            }
            .modifier(AttachmentMediaEditor(editor: photoEditing, scope: .contentCreation) { replacement, original in
                switch original {
                case .attachment(let attachment): appendAttachment(replacement, replacing: attachment)
                case .asset:
                    Task { await state.discardStagedAttachment(replacement, scope: .contentCreation) }
                case nil: appendAttachment(replacement)
                }
            })
        }
        .opacity(editorRetired ? 0 : 1)
        .allowsHitTesting(!editorRetired)
        .disabled(isClosing)
        .interactiveDismissDisabled(isPublishing || isPreparingFile || (editorAdmission != nil && values.hasWork))
        .confirmationDialog(localized("Keep this unfinished post?"), isPresented: $showsCloseChoices, titleVisibility: .visible) {
            Button(localized("Keep Draft")) { keep() }
                .disabled(!attachmentsAvailable || isPreparingFile || state.isPreparingCommunityPostAttachment)
                .accessibilityIdentifier("keep-content-draft")
            Button(localized("Discard Draft"), role: .destructive) { discard() }.accessibilityIdentifier("discard-content-draft")
            Button(localized("Keep Editing"), role: .cancel) { }.accessibilityIdentifier("continue-content-draft")
        }
        .task(id: state.communityPostComposer.admission?.id) {
            if let admission = state.communityPostComposer.admission {
                // A kept draft may reopen before SwiftUI retires the sheet's
                // appearance. Its new admission owns this editing session.
                guard editorAdmission?.id != admission.id else { return }
                editorScope = admission.scope
                editorAdmission = admission
                guard let saved = state.communityPostValues(for: admission) else {
                    await state.communityPostEditorDisappeared(admission)
                    dismiss()
                    return
                }
                editorRetired = false; isClosing = false; showsCloseChoices = false
                title = saved.title; bodyText = saved.body; showsTitle = saved.showsTitle
                selectedLabelIDs = saved.labelIDs; audience = saved.audience; attachments = saved.attachments
            } else if editorScope == nil, !state.isCommunityContext {
                editorScope = state.personalPresentationScope
                if let initialLabelID { selectedLabelIDs.insert(initialLabelID) }
            } else if editorScope == nil { dismiss() }
        }
        .onDisappear {
            let abandoned = attachments
            let admission = editorAdmission
            Task {
                if let admission { await state.communityPostEditorDisappeared(admission) }
                else { await state.discardStagedAttachments(abandoned, scope: .contentCreation) }
            }
        }
        .onChange(of: state.personalPresentationScope) { _, scope in
            guard let editorAdmission, scope != editorAdmission.scope else { return }
            editorRetired = true
            dismiss()
        }
        .modifier(MediaEditingWorkspace())
        .noticeAlert(state)
    }

    private var canPublish: Bool {
        (!bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) &&
            !isPublishing && !isClosing && !wasSubmitted && editorIsCurrent && attachmentsAvailable &&
            !isPreparingFile && !state.isPreparingCommunityPostAttachment
    }

    private var isOwnPersonalChannel: Bool {
        guard !state.isCommunityContext, let source = editorAdmission?.source ?? state.connection,
              let owner = editorAdmission?.owner ?? state.currentMemberIdentity else { return false }
        return source.baseURL == state.connection?.baseURL && source.accountID == state.connection?.accountID &&
            source.accountID == owner.accountID && owner == state.currentMemberIdentity
    }

    private var titleAction: some View {
        Button(localized("Title"), systemImage: "textformat.size") {
            isEditing = false; showsTitle = true; isEditingTitle = true
        }
        .labelStyle(.titleOnly)
        .accessibilityLabel(localized("Add a title"))
        .disabled(isPublishing || !attachmentsAvailable)
        .accessibilityIdentifier("content-add-title")
    }

    private var photoAction: some View {
        Button { photoEditing.choose(state: state) } label: {
            SwiftUI.Label(localized("Photo or Video"), systemImage: "photo.on.rectangle")
        }
        .accessibilityIdentifier("content-add-photo")
        .disabled(isPublishing || !attachmentsAvailable || isPreparingFile || state.isPreparingCommunityPostAttachment)
    }

    private var attachmentAction: some View {
        Menu {
            Button { showsFileImporter = true } label: {
                SwiftUI.Label(localized("Add File"), systemImage: "doc")
            }.accessibilityIdentifier("content-add-file")
            CameraMovieButton(capture: $capture)
            AudioAttachmentButton(capture: $capture)
        } label: {
            SwiftUI.Label(localized("Add attachment"), systemImage: "paperclip")
        }
        .accessibilityIdentifier("content-attachments")
        .disabled(isPublishing || !attachmentsAvailable || isPreparingFile || state.isPreparingCommunityPostAttachment)
    }

    private var values: CommunityPostComposer.Values {
        .init(title: title, body: bodyText, showsTitle: showsTitle, labelIDs: selectedLabelIDs,
              audience: audience, attachments: attachments)
    }
    private var editorIsCurrent: Bool {
        if let editorAdmission { return state.isCurrentCommunityPostEditor(editorAdmission) }
        return !state.isCommunityContext && state.isAuthenticated
    }
    private var wasSubmitted: Bool {
        guard let editorAdmission else { return false }
        return state.communityPostComposer.wasSubmitted(editorAdmission) &&
            state.canPublishPresentation(editorAdmission.scope.read.publication)
    }
    private var attachmentsAvailable: Bool { editorAdmission?.attachmentsAvailable ?? true }

    private func stopEditing() { isEditing = false; isEditingTitle = false }

    private func close() {
        if editorAdmission == nil || wasSubmitted { dismiss() }
        else if values.hasWork { stopEditing(); showsCloseChoices = true }
        else { discard() }
    }
    private func keep() {
        guard let editorAdmission, !isPreparingFile else { return }
        let saved = values
        isClosing = true
        Task { _ = await state.keepCommunityPostEditor(editorAdmission, values: saved); isClosing = false }
    }
    private func discard() {
        guard let editorAdmission else { dismiss(); return }
        isClosing = true
        Task { _ = await state.discardCommunityPostEditor(editorAdmission); isClosing = false }
    }

    private func appendAttachment(_ attachment: UploadAttachment, replacing original: UploadAttachment? = nil) {
        guard editorIsCurrent, state.communityPostComposer.isPresented, !wasSubmitted, !isPublishing,
              original.map({ attachments.contains($0) }) ?? true,
              editorAdmission.map({ state.admitCommunityPostAttachment(attachment, from: $0) }) ?? true else {
            let admission = editorAdmission
            Task {
                if let admission { await state.rejectCommunityPostAttachment(attachment, from: admission) }
                else { await state.discardStagedAttachment(attachment, scope: .contentCreation) }
            }
            return
        }
        if let original, let index = attachments.firstIndex(of: original) {
            attachments[index] = attachment
            let admission = editorAdmission
            Task {
                if let admission { await state.removeCommunityPostAttachment(original, from: admission) }
                else { await state.discardStagedAttachment(original, scope: .contentCreation) }
            }
        } else { attachments.append(attachment) }
    }

    private var topicSummary: String {
        let selected = state.labels.filter { selectedLabelIDs.contains($0.id) }
        if selected.isEmpty { return "Choose" }
        if selected.count == 1 { return selected[0].name }
        return "\(selected.count) selected"
    }

    private var defaultAudienceName: String {
        let labels = (editorAdmission?.source ?? state.connection)?.account?.systemLabels ?? []
        return labels.contains { [.membersOnly, .supportersOnly, .teamOnly].contains($0) }
            ? "Default audience" : "Everyone"
    }

    private var postAudienceDescription: String {
        let labels = ((editorAdmission?.source ?? state.connection)?.account?.systemLabels ?? []) + [audience].compactMap { $0 }
        if labels.contains(.teamOnly) {
            return "Only the team can read this post. Sharing its link does not change its audience."
        }
        if labels.contains(.supportersOnly) {
            return "Supporters and the team can read this post. Sharing its link does not change its audience."
        }
        if labels.contains(.membersOnly) {
            return "Members can read this post. Sharing its link does not make it public."
        }
        return "Anyone can read this post, including people who aren’t members."
    }

    private func publish() {
        guard canPublish else { return }
        let admission = editorAdmission
        let saved = values
        isPublishing = true
        Task {
            if let destination = await state.createContent(
                title: saved.title,
                body: saved.body,
                attachments: saved.attachments,
                labelIDs: Array(saved.labelIDs).sorted(),
                audience: saved.audience,
                communityPost: admission
            ) {
                didPublish(destination)
            }
            isPublishing = false
        }
    }

    private func addFile(_ url: URL, admission: CommunityPostComposer.Admission?) async {
        if let attachment = await state.prepareFileAttachment(
            url, scope: .contentCreation, communityPost: admission
        ) {
            appendAttachment(attachment)
        }
    }

    private func removeAttachments(at offsets: IndexSet) {
        let removed = offsets.map { attachments[$0] }
        let admission = editorAdmission
        attachments.remove(atOffsets: offsets)
        Task {
            if let admission {
                for attachment in removed { await state.removeCommunityPostAttachment(attachment, from: admission) }
            } else { await state.discardStagedAttachments(removed, scope: .contentCreation) }
        }
    }
}
