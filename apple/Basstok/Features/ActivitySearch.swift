import SwiftUI

enum ActivityRoute: Hashable {
    case content(StoryDestination)
}


@MainActor @Observable
final class MemberActivity {
    private(set) var page: ResourcePage<BasstokNotification>?
    private(set) var failed = false
    private var request: (id: UUID, more: Bool)?
    var loadingMore: Bool { request?.more == true }
    var items: [BasstokNotification] { page?.items ?? [] }

    func read(more: Bool, fetch: (UInt64) async throws -> ResourcePage<BasstokNotification>) async throws -> Bool {
        let offset: UInt64
        if more {
            guard request == nil, let next = page?.nextOffset else { return false }
            offset = next
        } else {
            failed = false
            offset = 0
        }
        let id = UUID()
        request = (id, more)
        defer {
            if request?.id == id { request = nil }
        }
        do {
            let result = try await fetch(offset)
            guard request?.id == id, !Task.isCancelled else { return false }
            if more {
                var rows = items
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
                page = .init(items: Array(rows.suffix(200)), nextOffset: result.nextOffset)
            } else {
                page = result
            }
            return true
        } catch {
            guard request?.id == id, !Task.isCancelled else {
                if let rejected = error as? BasstokAPIError, rejected.isSessionExpired || rejected.isDefinitivePresentationClosure {
                    throw rejected
                }
                return false
            }
            if !more, !(error is CancellationError) { failed = true }
            throw error
        }
    }

    func reset(to page: ResourcePage<BasstokNotification>? = nil) {
        self.page = page
        request = nil
        failed = false
    }

    func markRead(_ id: String) {
        guard var rows = page?.items, let index = rows.firstIndex(where: { $0.id == id }), !rows[index].read else { return }
        rows[index].read = true
        page = .init(items: rows, nextOffset: page?.nextOffset)
        request = nil
    }

    func remove(where matches: (BasstokNotification) -> Bool) {
        page = page.map { .init(items: $0.items.filter { !matches($0) }, nextOffset: $0.nextOffset) }
        request = nil
    }
}

struct ActivityView: View {
    @Binding var path: NavigationPath
    @Binding var expandedSelection: ExpandedDestination?
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        Group {
            if usesExpandedLayout {
                ExpandedActivityView(selection: $expandedSelection)
            } else {
                compactView
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .onChange(of: usesExpandedLayout) { _, isExpanded in
            guard !isExpanded, let expandedSelection else { return }
            switch expandedSelection {
            case let .content(destination):
                path = NavigationPath()
                path.append(ActivityRoute.content(destination))
            case let .chat(destination):
                state.requestedChatDestination = destination
            }
        }
    }

    private var usesExpandedLayout: Bool {
        horizontalSizeClass == .regular
    }

    private var compactView: some View {
        NavigationStack(path: $path) {
            ActivityList(open: open)
            .navigationTitle(localized("Activity"))
            .navigationDestination(for: ActivityRoute.self) { route in
                switch route {
                case let .content(destination):
                    ContentDetailView(destination: destination)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DestinationBackButton(destination: .home, title: localized("News")) }
                if state.isAuthenticated,
                   !state.activity.items.isEmpty,
                   !state.pushAuthorizationDenied {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await state.enablePushNotifications() }
                        } label: {
                            SwiftUI.Label(localized("Enable notifications"), systemImage: "bell.badge")
                        }
                        .accessibilityIdentifier("enable-notifications")
                    }
                }
            }
        }
    }

    private func open(_ notification: BasstokNotification) {
        Task { await state.openNotification(notification) }
        switch notification.kind {
        case .contentComment:
            guard let contentID = notification.contentID else { return }
            path.append(ActivityRoute.content(StoryDestination(
                contentID: contentID,
                commentID: notification.commentID
            )))
        case .message:
            guard let chatID = notification.chatID else { return }
            state.requestedChatDestination = ChatDestination(
                chatID: chatID,
                messageID: notification.messageID
            )
        case .email:
            guard let email = notification.email else { return }
            state.requestedEmailDestination = email
            if !state.isCommunityContext { state.selectedTab = .email }
        case .phoneText, .phoneFax:
            return
        case .linkedWebsite:
            return
        }
    }
}

struct ActivityList: View {
    let open: (BasstokNotification) -> Void
    @Environment(AppState.self) private var state
    @State private var unreadOnly = false

    private var visibleNotifications: [BasstokNotification] {
        state.activity.items.filter { !unreadOnly || !$0.read }
    }

    var body: some View {
        Group {
            if !state.isAuthenticated {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Your activity"), systemImage: "bell")
                } description: {
                    Text(localized("Recover your account to see your replies and messages."))
                        .foregroundStyle(.secondary)
                } actions: {
                    Button(localized("Recover account")) { state.showsAuthentication = true }
                        .basstokProminentButton()
                }
            } else {
                List {
                    if state.activity.items.isEmpty, state.activity.page?.nextOffset == nil {
                        if state.activity.page != nil {
                            ContentUnavailableView {
                                SwiftUI.Label(localized("You’re all caught up"), systemImage: "checkmark.circle")
                            } description: {
                                Text(localized("Replies and other updates will appear here."))
                            } actions: {
                                notificationPermissionButton
                            }
                        } else if !state.activity.failed {
                            ContentUnavailableView(localized("Activity"), systemImage: "bell")
                        }
                    }
                    if state.activity.failed {
                        Section {
                            Text(localized("Activity couldn’t refresh.")).foregroundStyle(.secondary)
                            Button(localized("Try Again")) { Task { _ = await state.refreshNotifications() } }
                                .accessibilityIdentifier("activity-retry")
                        }
                    }
                    if state.pushAuthorizationDenied {
                        Section {
                            SwiftUI.Label(
                                localized("Notifications are off. You can change this in Settings."),
                                systemImage: "bell.slash"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        ForEach(visibleNotifications) { notification in
                            Button { open(notification) } label: {
                                NotificationRow(notification: notification)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("activity-\(notification.id)")
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    Task { await state.dismissActivityNotification(notification) }
                                } label: {
                                    SwiftUI.Label(localized("Delete"), systemImage: "trash")
                                }
                                if !notification.read {
                                    Button {
                                        Task { await state.markActivityNotificationRead(notification) }
                                    } label: {
                                        SwiftUI.Label(localized("Mark as Read"), systemImage: "envelope.open")
                                    }.tint(Color.accentColor)
                                }
                            }
                        }
                    }
                    if unreadOnly, visibleNotifications.isEmpty, state.activity.page != nil {
                        Text(localized("No unread activity"))
                            .foregroundStyle(.secondary)
                    }
                    if state.activity.page?.nextOffset != nil {
                        Button(localized("Load more")) {
                            Task { _ = await state.refreshNotifications(more: true) }
                        }
                        .allowsHitTesting(!state.activity.loadingMore)
                        .accessibilityIdentifier("activity-load-more")
                    }
                }
                .listStyle(.plain)
                .refreshable { _ = await state.refreshNotifications() }
            }
        }
        .toolbar {
            if state.isAuthenticated, !state.activity.items.isEmpty {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        unreadOnly.toggle()
                    } label: {
                        SwiftUI.Label(localized(unreadOnly ? "Show All Activity" : "Filter Unread"),
                            systemImage: unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityIdentifier("activity-unread-filter")
                    .accessibilityAddTraits(unreadOnly ? .isSelected : [])
                    Spacer()
                    if unreadOnly {
                        Text(localized("Filtered by: Unread")).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("activity-unread-status")
                    }
                    Spacer()
                }
            }
        }
        .task(id: state.personalPresentationScope) { _ = await state.refreshNotifications() }
    }

    @ViewBuilder private var notificationPermissionButton: some View {
        if state.pushAuthorizationDenied {
            Text(localized("Notifications are off. You can change this in Settings."))
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Button {
                Task { await state.enablePushNotifications() }
            } label: {
                SwiftUI.Label(localized("Notify Me"), systemImage: "bell.badge")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("enable-notifications")
        }
    }
}

struct NotificationRow: View {
    let notification: BasstokNotification

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            UnreadIndicator(unread: !notification.read, announcesUnread: true)
                .padding(.top, 7)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(headline).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 0)
                    if let date = notification.createdAt?.basstokDate {
                        Text(date.basstokRelativeText).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                if !notification.targetLabel.isEmpty {
                    Text(notification.targetLabel)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if !notification.preview.isEmpty, notification.preview != notification.targetLabel {
                    Text(notification.preview)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var headline: String {
        let name = notification.actorMember?.displayName
        switch notification.kind {
        case .contentComment:
            return name.map { "\($0) replied" } ?? localized("New reply")
        case .message:
            return name.map { localized("{0} sent a message", $0) } ?? localized("New message")
        case .email:
            return localized("New email")
        case .phoneText:
            return localized("New text message")
        case .phoneFax:
            return localized("New fax")
        case .linkedWebsite:
            return localized("Website activity")
        }
    }
}


@MainActor @Observable
final class StorySearchPresentation {
    struct Read: Equatable {
        fileprivate let id = UUID()
        let query: String
        let offset: UInt64?
    }

    private(set) var results: [StorySearchHit] = []
    private(set) var completedQuery: String?
    private(set) var nextOffset: UInt64?
    private(set) var failedQuery: String?
    @ObservationIgnored private var request: Read?

    func begin(_ query: String, more: Bool = false) -> Read? {
        guard !query.isEmpty else { clear(); return nil }
        if more {
            guard request == nil, completedQuery == query, nextOffset != nil else { return nil }
        } else {
            failedQuery = nil
        }
        let read = Read(query: query, offset: more ? nextOffset : nil)
        request = read
        return read
    }

    func isCurrent(_ read: Read) -> Bool { request == read }

    func accept(_ page: ResourcePage<StorySearchHit>, for read: Read) {
        guard isCurrent(read) else { return }
        if read.offset == nil {
            results = page.items
        } else {
            var known = Set(results.map(\.id))
            results.append(contentsOf: page.items.filter { known.insert($0.id).inserted })
            if results.count > 200 { results.removeFirst(results.count - 200) }
        }
        completedQuery = read.query
        nextOffset = page.nextOffset
    }

    func fail(_ read: Read) {
        if isCurrent(read), read.offset == nil { failedQuery = read.query }
    }

    func finish(_ read: Read) {
        if isCurrent(read) { request = nil }
    }

    func removeStory(_ id: String) {
        // A response issued before an edit or access closure cannot restore its old snippet.
        request = nil
        results.removeAll { $0.contentID == id }
    }

    func clear() {
        request = nil
        results = []
        nextOffset = nil
        completedQuery = nil
        failedQuery = nil
    }
}

extension AppState {
    func searchAfterTyping(_ phrase: String) async {
        if !phrase.isEmpty {
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        await search(phrase)
    }
}

struct SearchView: View {
    @Binding var path: NavigationPath
    @Binding var expandedSelection: StoryDestination?
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var query = ""

    var body: some View {
        Group {
            if usesExpandedLayout {
                ExpandedSearchView(query: $query, selection: $expandedSelection)
            } else {
                compactView
            }
        }
        .task(id: query) {
            let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if phrase.isEmpty { expandedSelection = nil }
            await state.searchAfterTyping(phrase)
        }
        .onChange(of: usesExpandedLayout) { _, isExpanded in
            guard !isExpanded, let expandedSelection else { return }
            path = NavigationPath()
            path.append(expandedSelection)
        }
    }

    private var usesExpandedLayout: Bool {
        horizontalSizeClass == .regular
    }

    private var compactView: some View {
        NavigationStack(path: $path) {
            SearchResults(
                query: query,
                selection: $expandedSelection,
                open: { path.append($0) }
            )
            .navigationTitle(localized("Search"))
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: localized("Search")
            )
            .navigationDestination(for: StoryDestination.self) { destination in
                ContentDetailView(destination: destination)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { DestinationBackButton(destination: .home, title: state.connection?.account?.name ?? localized("News")) }
            }

        }
    }

}

struct SearchResults: View {
    let query: String
    @Binding var selection: StoryDestination?
    let open: (StoryDestination) -> Void
    @Environment(AppState.self) private var state

    private var phrase: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Search"), systemImage: "magnifyingglass")
                }
            } else {
                List(selection: $selection) {
                    if state.storySearch.results.isEmpty {
                        if state.storySearch.completedQuery == phrase, state.storySearch.nextOffset == nil {
                            ContentUnavailableView.search(text: phrase)
                        } else if state.storySearch.failedQuery != phrase {
                            ContentUnavailableView {
                                SwiftUI.Label(localized("Search"), systemImage: "magnifyingglass")
                            } description: { Text(verbatim: phrase) }
                        }
                    } else if let completed = state.storySearch.completedQuery, completed != phrase {
                        Text(localized("Results for “{0}”", completed)).font(.footnote).foregroundStyle(.secondary)
                    }
                    if state.storySearch.failedQuery == phrase {
                        Section {
                            Text(localized("Search didn’t finish.")).foregroundStyle(.secondary)
                            Button(localized("Try Again")) { Task { await state.search(phrase) } }
                                .accessibilityIdentifier("search-retry")
                        }
                    }

                    ForEach(state.storySearch.results) { result in
                        let destination = StoryDestination(
                            contentID: result.contentID,
                            commentID: result.commentID
                        )
                        Button {
                            open(destination)
                        } label: {
                            SearchResultRow(result: result)
                        }
                        .buttonStyle(.plain)
                        .tag(destination)
                        .accessibilityIdentifier("search-result-\(result.contentID)")
                        .task {
                            if result.id == state.storySearch.results.last?.id {
                                await state.search(query, more: true)
                            }
                        }
                    }
                    if state.storySearch.completedQuery == phrase, state.storySearch.nextOffset != nil {
                        Button(localized("More results")) {
                            Task { await state.search(query, more: true) }
                        }
                        .accessibilityIdentifier("search-load-more")
                    }
                }
                .listStyle(.plain)
                .tint(.primary)
                .scrollDismissesKeyboard(.immediately)
            }
        }
    }
}

struct SearchResultRow: View {
    let result: StorySearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(result.title.nilIfEmpty ?? localized(result.commentID == nil ? "Post" : "Reply"))
                    .font(.headline).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
                if let date = result.createdAt?.basstokDate {
                    Text(date.basstokRelativeText).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            if result.commentID != nil, !result.title.isEmpty {
                Text(localized("Reply"))
                    .foregroundStyle(.primary)
            }
            Text(result.excerpt)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if !result.labels.isEmpty {
                Text(result.labels.map(\.name).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

// Foreground source lists stay with their existing linked-reader owner. These
// are source targets and source-declared hints, never Basstok notifications.
struct XenForoDiscoveryList: View {
    let page: WebsiteReaderPage
    let open: (WebsiteReaderReference) -> Void
    let more: (String) -> Void

    var body: some View {
        List {
            if page.entries.isEmpty {
                ContentUnavailableView(localized(page.kind == .alerts ? "You’re all caught up" : "No results"),
                    systemImage: page.kind == .alerts ? "bell" : "magnifyingglass")
            }
            ForEach(Array(page.entries.enumerated()), id: \.offset) { position, entry in
                Button { open(entry) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        if page.kind == .alerts {
                            UnreadIndicator(unread: entry.unread == true, announcesUnread: true)
                                .padding(.top, 7)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.label).font(page.kind == .search ? .headline : .body).foregroundStyle(.primary)
                            if let excerpt = entry.excerpt {
                                Text(excerpt).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("website-discovery-" + (entry.alert?.value ?? entry.post?.value ?? String(position)))
            }
            if let previous = page.previous {
                Button(localized("Earlier page")) { more(previous) }
                    .accessibilityIdentifier("website-discovery-previous")
            }
            if let next = page.next {
                Button(localized("More results")) { more(next) }
                    .accessibilityIdentifier("website-discovery-next")
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
    }
}

struct XenForoSearchView: View {
    @Bindable var owner: WebsiteReaderOwner
    let link: LinkedWebsite
    let search: XenForoSearch
    let admittedScope: PersonalPresentation.Scope
    @Binding var query: String
    @Binding var destination: WebsiteReaderRoute?
    let submission: Int
    @Environment(AppState.self) private var state
    @State private var submittedQuery = ""
    @State private var revision = 0
    @State private var startedRevision = 0
    @State private var requestedURL: String?
    @State private var page: WebsiteReaderPage?
    @State private var failure: String?
    @State private var busy = false

    var body: some View {
        Group {
            if let page, current {
                XenForoDiscoveryList(page: page, open: open, more: requestPage)
            } else if busy {
                ProgressView(localized("Searching…"))
            } else if let failure {
                ContentUnavailableView(localized("Search unavailable"), systemImage: "magnifyingglass",
                    description: Text(failure))
            } else {
                ContentUnavailableView(localized("Search"), systemImage: "magnifyingglass")
            }
        }
        .onChange(of: submission, initial: true) {
            guard submission > 0 else { return }
            submittedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            requestedURL = nil; revision &+= 1
        }
        .onChange(of: query) { _, value in
            if destination == nil, value.trimmingCharacters(in: .whitespacesAndNewlines) != submittedQuery { page = nil; failure = nil }
        }
        .onChange(of: destination) { previous, current in
            if previous != nil, current == nil, page != nil { query = submittedQuery }
        }
        .navigationDestination(item: $destination) { target in
            LinkedWebsiteReaderView(link: link, initialURL: target.address, admittedScope: admittedScope,
                owner: owner, expectedResource: target.resource, expectedPost: target.post)
        }
        .safeAreaInset(edge: .top) {
            if let failure, page != nil {
                HStack {
                    Text(failure).font(.footnote)
                    Spacer()
                    Button(localized("Retry")) { revision &+= 1 }
                }.padding().background(.bar)
            }
        }
        .task(id: revision) { if revision > 0, revision != startedRevision { await load() } }
        .onChange(of: current) { _, current in if !current { page = nil; failure = nil } }
    }

    private var current: Bool {
        !owner.retired && owner.link == link && owner.context?.permitsPublication(in: state) == true
    }

    private func requestPage(_ address: String) {
        requestedURL = address; revision &+= 1
    }

    private func open(_ entry: WebsiteReaderReference) {
        guard current, let address = websiteReaderAddress(entry.url, baseURL: link.base_url) else { return }
        destination = WebsiteReaderRoute(address: address, resource: entry.resource, post: entry.post)
    }

    @MainActor private func load() async {
        guard current, let context = owner.context, !submittedQuery.isEmpty else { return }
        let request = revision
        startedRevision = request
        let phrase = submittedQuery
        let address = requestedURL ?? search.url
        let isContinuation = requestedURL != nil
        busy = true; failure = nil
        defer { if revision == request { busy = false } }
        do {
            let value = try await owner.readPage(address, resource: nil, searchQuery: isContinuation ? nil : phrase, searchResult: isContinuation, in: state)
            guard current, owner.context == context, revision == request, !Task.isCancelled,
                  query.trimmingCharacters(in: .whitespacesAndNewlines) == phrase else { return }
            if !isContinuation { owner.receiveSearchAvailability(value, for: search) }
            guard value.state == .ready, value.kind == .search, value.source_name == link.source_name else {
                page = nil
                if value.state == .needsSignIn || value.state == .needsInteraction { owner.clearSourceEditing() }
                failure = localized("This search isn’t available from the website. Try it in Safari.")
                return
            }
            page = value
            requestedURL = value.url
        } catch {
            guard current, owner.context == context, revision == request, !Task.isCancelled else { return }
            if let error = error as? BasstokAPIError, error.isDefinitivePresentationClosure {
                page = nil; owner.clearSourceEditing()
            }
            failure = localized("Couldn’t search this website. Try again.")
        }
    }
}
