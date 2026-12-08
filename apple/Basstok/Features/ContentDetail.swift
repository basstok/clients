import PhotosUI
import SwiftUI
import UIKit





import UniformTypeIdentifiers

struct StoryDetailData: Equatable, Sendable {
    var content: Story
    var comments: [Reply]
    var nextCommentOffset: UInt64?
    var capabilities: StoryCapabilities
    var reactions = ReactionSummary()
    var subscribed = false
    var commentReactions: [String: ReactionSummary]? = nil
    var commentsLoaded = true
    var summary: StorySummary? = nil
}

enum StoryDetailState: Equatable, Sendable {
    case preview(StorySummary, failed: Bool = false)
    case current(StoryDetailData)
    case saved(StoryDetailData)
    case unavailable

    var data: StoryDetailData? {
        switch self {
        case let .current(data), let .saved(data): return data
        case .preview, .unavailable: return nil
        }
    }

    var previewSummary: StorySummary? {
        if case .preview(let summary, _) = self { return summary }
        return nil
    }

    var previewFailed: Bool {
        if case .preview(_, let failed) = self { return failed }
        return false
    }

    var isSaved: Bool {
        if case .saved = self { return true }
        return false
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    func replacingData(_ data: StoryDetailData) -> Self {
        switch self {
        case .current: return .current(data)
        case .saved: return .saved(data)
        case .preview, .unavailable: return self
        }
    }
}


@MainActor @Observable
final class StoryDetailPresentation {
    enum Read: Hashable { case story, earlierReplies }

    nonisolated static let maximumInactiveStories = 8
    nonisolated static let maximumInactiveReplies = 200
    private(set) var entries: [StoryDestination: StoryDetailState] = [:]
    @ObservationIgnored private var readers: [UUID: StoryDestination] = [:]
    @ObservationIgnored private var reads: [StoryDestination: [Read: UUID]] = [:]
    @ObservationIgnored private var recency: [StoryDestination] = []

    subscript(resource: StoryDestination) -> StoryDetailState? {
        get { entries[resource] }
        set {
            if entries[resource] == nil, let newValue, !newValue.isUnavailable { recordUse(resource) }
            entries[resource] = newValue
        }
    }

    func setReader(_ id: UUID, destination: StoryDestination?, pendingReplies: Set<String>) {
        let resource = destination?.contentResource
        readers[id] = resource
        if let resource { recordUse(resource) }
        trim(pendingReplies: pendingReplies)
    }

    func beginRead(_ resource: StoryDestination, kind: Read = .story) -> UUID {
        let id = UUID()
        reads[resource, default: [:]][kind] = id
        recordUse(resource)
        return id
    }

    func isCurrentRead(_ id: UUID, of resource: StoryDestination, kind: Read = .story) -> Bool {
        reads[resource]?[kind] == id
    }

    func endRead(_ id: UUID, of resource: StoryDestination, kind: Read = .story, pendingReplies: Set<String>) {
        guard isCurrentRead(id, of: resource, kind: kind) else { return }
        reads[resource]?[kind] = nil
        if reads[resource]?.isEmpty == true { reads[resource] = nil }
        trim(pendingReplies: pendingReplies)
    }

    func retire(_ resource: StoryDestination) {
        reads[resource] = nil
        recency.removeAll { $0 == resource }
        entries[resource] = .unavailable
    }

    func retire(source: StoryReadContext) {
        for resource in Set(entries.keys).union(reads.keys) where resource.readContext == source {
            retire(resource)
        }
    }

    func reset(keepingUnavailable: Bool = false) {
        entries = keepingUnavailable ? entries.mapValues { _ in .unavailable } : [:]
        readers.removeAll()
        reads.removeAll()
        recency.removeAll()
    }

    private func recordUse(_ resource: StoryDestination) {
        recency.removeAll { $0 == resource }
        recency.append(resource)
    }

    // Visible readers keep their windows. Inactive windows share one budget.
    func trim(pendingReplies: Set<String>) {
        let visible = Set(readers.values)
        var remainingStories = Self.maximumInactiveStories
        var remainingReplies = Self.maximumInactiveReplies
        let retained = recency.reversed().filter { resource in
            if visible.contains(resource) || reads[resource] != nil { return true }
            // Retain closure markers so a previously rejected summary cannot be shown.
            guard let state = entries[resource], !state.isUnavailable else { return false }
            let replies = state.data?.comments ?? []
            // The existing bounded outbox still owns unsettled Replies.
            if resource.readContext.isMembership, !pendingReplies.isEmpty,
               replies.contains(where: { pendingReplies.contains($0.id) }) { return true }
            guard remainingStories > 0, replies.count <= remainingReplies else {
                entries[resource] = nil
                return false
            }
            remainingStories -= 1
            remainingReplies -= replies.count
            return true
        }
        recency = Array(retained.reversed())
    }
}

struct ThreadedReply: Identifiable {
    let comment: Reply
    let depth: Int
    let parentAuthor: Authorship?
    var id: String { comment.id }
    // Indentation saturates after three levels. Keep an explicit target there
    // and when this page does not contain the parent.
    var needsParentContext: Bool { comment.parentID != nil && (depth == 0 || depth > 3) }
}

// Presentation of the loaded page only. Missing parents remain explicit;
// canonical ordering and pagination still come from the server.
func commentThread(_ comments: [Reply]) -> [ThreadedReply] {
    let identities = Set(comments.map(\.id))
    let children = Dictionary(grouping: comments, by: { $0.parentID ?? "" })
    var stack = comments.filter { $0.parentID.map { !identities.contains($0) } ?? true }
        .reversed().map { ($0, 0, nil as Authorship?) }
    var visited = Set<String>()
    var result: [ThreadedReply] = []
    while let (comment, depth, parentAuthor) = stack.popLast() {
        guard visited.insert(comment.id).inserted else { continue }
        result.append(.init(comment: comment, depth: depth, parentAuthor: parentAuthor))
        for child in (children[comment.id] ?? []).reversed() {
            stack.append((child, depth + 1, comment.authorship))
        }
    }
    // Malformed/cyclic client input never loops or silently hides a row.
    // Engine admission remains the authorization owner.
    for comment in comments where !visited.contains(comment.id) {
        result.append(.init(comment: comment, depth: 0, parentAuthor: nil))
    }
    return result
}

private struct ContentEngagementView<Actions: View>: View {
    @Environment(AppState.self) private var state
    let destination: StoryDestination
    let detail: StoryDetailData
    @ViewBuilder var actions: () -> Actions
    @State private var saving = false

    var body: some View {
        CommunityReactionControl(destination: destination, summary: detail.reactions,
            canEngage: destination.readContext.isMembership && detail.capabilities.canEngage,
            identifier: "content-actions") {
                actions()
                followAction
            }
            .accessibilityValue([localized(detail.reactions.memberReaction?.rawValue ?? "React"),
                destination.readContext.isMembership ? localized(detail.subscribed ? "Following" : "Not following") : ""]
                .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    @ViewBuilder private var followAction: some View {
        if destination.readContext.isMembership {
            Button(detail.subscribed ? localized("Unfollow post") : localized("Follow post"),
                systemImage: detail.subscribed ? "minus.circle" : "plus.circle") {
                guard state.isAuthenticated else { state.showsAuthentication = true; return }
                saving = true
                Task {
                    await state.setContentSubscription(destination, subscribed: !detail.subscribed)
                    saving = false
                }
            }
            .accessibilityIdentifier("content-follow")
            .disabled(saving || (state.isAuthenticated && !detail.capabilities.canEngage))
        }
    }
}

private struct ContentNavigationAppearance: UIViewControllerRepresentable {
    let appeared: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.appeared = appeared
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.appeared = appeared
    }

    final class Controller: UIViewController {
        var appeared: () -> Void = {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appeared()
        }
    }
}

struct StoryDetailReader: ViewModifier {
    @Environment(AppState.self) private var state
    @State private var reader: UUID?
    let destination: StoryDestination

    init(destination: StoryDestination) {
        self.destination = destination
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard reader == nil else { return }
                let id = UUID()
                reader = id
                state.setStoryDetailReader(id, destination: destination)
            }
            .onChange(of: destination) { _, destination in
                if let reader { state.setStoryDetailReader(reader, destination: destination) }
            }
            .onDisappear {
                guard let reader else { return }
                state.setStoryDetailReader(reader, destination: nil)
                self.reader = nil
            }
    }
}

struct ContentDetailView: View {
    @Environment(AppState.self) private var state
    let destination: StoryDestination
    @State private var replyTarget: AppState.CommunityReplyParent?
    @State private var publishedEdit: PublishedTextEditTarget?
    @State private var commentPosition = ScrollPosition(idType: String.self)
    @State private var navigationAppeared = false
    @State private var reportOpening: SafetyReportOpening?
    @State private var custodyOpening: PersonalCustodyOpening?

    private var resource: StoryDestination { destination.contentResource }
    private var detail: StoryDetailData? { state.contentDetails[resource]?.data }
    private var content: Story? { detail?.content }
    private var comments: [Reply] { detail?.comments ?? [] }
    private var availableCommentID: String? {
        destination.commentID.flatMap { target in
            comments.contains { $0.id == target } ? target : nil
        }
    }
    private var canComment: Bool {
        resource.readContext.isMembership && detail?.capabilities.canComment == true
    }
    private var canModerate: Bool {
        resource.readContext.isMembership && detail?.capabilities.canModerate == true
    }

    private var presentsMemberActions: Bool {
        resource.readContext.isMembership && state.isAuthenticated && state.connection != nil && state.currentMemberIdentity != nil
    }

    @ViewBuilder private func articleActionItems(_ content: Story) -> some View {
        if presentsMemberActions {
            if canEdit(content.authorship) {
                Button("Edit", systemImage: "pencil") {
                    publishedEdit = .init(resource: .content(resource, content),
                        fence: state.presentationPublicationFence())
                }.accessibilityIdentifier("edit-content")
            }
            if canCopy(content.authorship), !state.pendingMutationIDs.contains(resource.contentID),
               !state.failedMutationIDs.contains(resource.contentID) {
                Button(localized("Keep a personal copy"), systemImage: "doc.on.doc") {
                    openPersonalCopy()
                }.accessibilityIdentifier("keep-personal-copy-story")
            }
            if canModerate {
                Section(localized("Moderation")) {
                    if content.systemLabels.contains(.needsReview) ||
                        content.systemLabels.contains(.hidden) {
                        Button(localized("Publish"), systemImage: "checkmark.circle") {
                            Task {
                                await state.replaceContentModeration(
                                    resource, with: nil
                                )
                            }
                        }
                    }
                    if !content.systemLabels.contains(.needsReview) {
                        Button(localized("Send for review"), systemImage: "clock.badge.questionmark") {
                            Task {
                                await state.replaceContentModeration(
                                    resource, with: .needsReview
                                )
                            }
                        }
                    }
                    if !content.systemLabels.contains(.hidden) {
                        Button(localized("Hide"), systemImage: "eye.slash", role: .destructive) {
                            Task {
                                await state.replaceContentModeration(
                                    resource, with: .hidden
                                )
                            }
                        }
                    }
                }
                Menu(localized("Content access"), systemImage: "lock") {
                    ContentAudienceActions(
                        selected: content.systemLabels.first {
                            [.membersOnly, .supportersOnly, .teamOnly].contains($0)
                        }
                    ) { audience in
                        Task {
                            await state.replaceContentAudience(
                                resource, with: audience
                            )
                        }
                    }
                }
                Button(
                    content.systemLabels.contains(.repliesPaused)
                        ? localized("Resume replies") : localized("Pause replies"),
                    systemImage: content.systemLabels.contains(.repliesPaused)
                        ? "bubble.left.and.bubble.right" : "pause.circle"
                ) {
                    Task {
                        await state.setContentRepliesPaused(
                            resource,
                            paused: !content.systemLabels.contains(.repliesPaused)
                        )
                    }
                }
                Button(
                    content.systemLabels.contains(.featured)
                        ? localized("Remove from featured") : localized("Feature"),
                    systemImage: content.systemLabels.contains(.featured)
                        ? "star.slash" : "star"
                ) {
                    Task {
                        await state.setContentFeatured(
                            resource,
                            featured: !content.systemLabels.contains(.featured)
                        )
                    }
                }
                Divider()
            }
            Section(localized("Safety")) {
                Button(localized("Report Post"), systemImage: "exclamationmark.bubble") {
                    reportOpening = .init(subject: .content(content.id), fence: state.presentationPublicationFence())
                }
                if let authorID = content.authorship.memberID,
                   authorID != state.member?.id {
                    Button(localized("Block Member"), systemImage: "person.crop.circle.badge.xmark", role: .destructive) {
                        guard let accountID = state.connection?.accountID else { return }
                        Task { await state.blockMember(id: MemberIdentity(accountID: accountID, memberID: authorID)) }
                    }
                }
            }
        }
    }

    var body: some View {
        Group {
            if let content {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ContentArticle(content: content, canModerate: canModerate)
                            .padding(.top, 10)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("content-detail-\(content.id)")

                        if let detail, detail.commentsLoaded {
                            CommunityReactionResults(destination: resource, summary: detail.reactions)
                                .padding(.horizontal).padding(.top, 16)
                        }

                        Divider()
                            .padding(.top, 20)

                        if comments.isEmpty, detail?.commentsLoaded == false {
                            Text(localized("Replies")).font(.title2.bold())
                                .accessibilityAddTraits(.isHeader).padding()
                            if state.contentDetails[resource]?.isSaved == true {
                                Button(localized("Try Again")) { Task { await state.loadContent(destination) } }
                                    .padding(.horizontal)
                            }
                        } else if comments.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(localized(content.systemLabels.contains(.repliesPaused)
                                    ? "Replies paused" : "No replies yet")).font(.headline)
                                if content.systemLabels.contains(.repliesPaused) {
                                    Text(localized("New replies are paused for this post."))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                } else if canComment || (resource.readContext.isMembership && !state.isAuthenticated) {
                                    Text(localized("Be the first to reply."))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            .padding()
                        } else {
                            Text(localized("Replies")).font(.title2.bold())
                                .accessibilityAddTraits(.isHeader).padding()
                        }
                        if detail?.nextCommentOffset != nil {
                            Button(localized("Load Earlier Replies")) {
                                Task { await state.loadEarlierComments(resource) }
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .accessibilityIdentifier("load-earlier-replies")
                        }
                        ForEach(commentThread(comments)) { item in
                            let comment = item.comment
                            // One stable lazy child per Comment, including its separator.
                            VStack(alignment: .leading, spacing: 0) {
                                CommentRow(
                                    comment: comment,
                                    parentAuthor: item.parentAuthor,
                                    depth: item.depth,
                                    needsParentContext: item.needsParentContext,
                                    contentID: resource.contentID,
                                    readContext: resource.readContext,
                                    pending: resource.readContext.isMembership && state.pendingMutationIDs.contains(comment.id),
                                    failed: resource.readContext.isMembership && state.failedMutationIDs.contains(comment.id),
                                    shareURL: resource.readContext.isMembership && (state.pendingMutationIDs.contains(comment.id) ||
                                        state.failedMutationIDs.contains(comment.id)) ? nil : contentShareURL(
                                            origin: resource.readContext.origin(membership: state.connection?.baseURL),
                                            publicPath: content.publicPath,
                                            commentID: comment.id
                                        ),
                                    canModerate: canModerate,
                                    canEngage: resource.readContext.isMembership && detail?.capabilities.canEngage == true,
                                    showsReplyAction: canComment || (resource.readContext.isMembership && !state.isAuthenticated),
                                    onReply: {
                                        if canComment { replyTarget = .init(comment) }
                                        else { state.showsAuthentication = true }
                                    },
                                    onEdit: canEdit(comment.authorship) &&
                                        !state.pendingMutationIDs.contains(comment.id) &&
                                        !state.failedMutationIDs.contains(comment.id) ? {
                                        publishedEdit = .init(resource: .comment(resource, comment),
                                            fence: state.presentationPublicationFence())
                                    } : nil,
                                    onKeepCopy: canCopy(comment.authorship) &&
                                        !state.pendingMutationIDs.contains(comment.id) &&
                                        !state.failedMutationIDs.contains(comment.id) ? {
                                        openPersonalCopy(replyID: comment.id)
                                    } : nil
                                )
                                Divider().padding(.leading, 16 + CGFloat(min(item.depth, 3)) * 16)
                            }
                            .id(comment.id)
                        }
                    }
                    .scrollTargetLayout()
                    .readableColumn()
                }
                .refreshable { await state.loadContent(destination) }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("content-scroll-\(resource.contentID)-\(destination.commentID ?? "post")")
                .scrollPosition($commentPosition)
                .background {
                    ContentNavigationAppearance { navigationAppeared = true }
                        .frame(width: 0, height: 0)
                }
                .task(id: navigationAppeared ? availableCommentID : nil) {
                    if navigationAppeared, let commentID = availableCommentID {
                        commentPosition.scrollTo(id: commentID, anchor: .top)
                    }
                }
            } else if let summary = state.contentDetails[resource]?.previewSummary {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ContentSummaryArticle(summary: summary, readContext: resource.readContext)
                        if state.contentDetails[resource]?.previewFailed == true {
                            Button(localized("Try Again")) { Task { await state.loadContent(destination) } }
                                .padding(.horizontal)
                        }
                    }.padding(.top, 10).readableColumn()
                }
                .refreshable { await state.loadContent(destination) }
            } else if state.contentDetails[resource]?.isUnavailable == true {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Content unavailable"), systemImage: "lock")
                } description: {
                    Text(localized("It may have been removed, or your access may have changed."))
                        .foregroundStyle(Color.primary.opacity(0.72))
                } actions: {
                    Button("Try Again") { Task { await state.loadContent(destination) } }
                }
            } else {
                ProgressView(localized("Opening Content…"))
            }
        }
        // The article owns its readable headline; native Back and Share remain
        // available without repeating that headline in the navigation bar.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if canComment {
                    ReplyComposer(destination: resource, replyTarget: $replyTarget)
                } else if content?.systemLabels.contains(.repliesPaused) == false,
                          resource.readContext.isMembership, !state.isAuthenticated {
                    SignInToReplyBar()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("content-reply-bar-\(resource.contentID)-\(destination.commentID ?? "post")")
        }
        .toolbar {
            if let shareURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: shareURL) {
                        SwiftUI.Label(localized("Share Content"), systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("share-content")
                }
            }
            if let content, detail?.commentsLoaded == true || presentsMemberActions {
                if #available(iOS 26.0, *), shareURL != nil {
                    // Keep More in its own system toolbar item, as in Chat.
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let detail, detail.commentsLoaded {
                        ContentEngagementView(destination: resource, detail: detail) { articleActionItems(content) }
                    } else {
                        NewsMoreMenu(identifier: "content-actions") { articleActionItems(content) }
                    }
                }
            }
        }
        .task(id: destination) {
            await state.loadContent(destination)
            await state.observeContent(destination)
        }
        .modifier(StoryDetailReader(destination: resource))
        .onChange(of: state.member?.id) { _, _ in
            Task { await state.loadContent(destination) }
        }
        .environment(\.contentReadContext, resource.readContext)
        .environment(\.storyMediaSummary, detail?.summary)
        .modifier(MediaEditingWorkspace())
        .sheet(item: $reportOpening) { SafetyReportForm(opening: $0) }
        .sheet(item: $publishedEdit) { target in
            PublishedTextEditor(target: target).noticeAlert(state)
        }
        .sheet(item: $custodyOpening) { opening in
            NavigationStack {
                PersonalCustodyReviewView(opening: opening, showsDone: true)
            }
            .presentationDetents([.large])
        }
    }

    private func canEdit(_ authorship: Authorship) -> Bool {
        resource.readContext.isMembership && state.isAuthenticated && (canModerate ||
            (authorship.memberID != nil && authorship.memberID == state.member?.id))
    }

    private func canCopy(_ authorship: Authorship) -> Bool {
        resource.readContext.isMembership && state.canUsePersonalCustody &&
            authorship.memberID != nil && authorship.memberID == state.currentMemberIdentity?.memberID
    }

    private func openPersonalCopy(replyID: String? = nil) {
        custodyOpening = .init(selection: .contribution(.init(storyID: resource.contentID, replyID: replyID)),
                              fence: state.presentationPublicationFence())
    }

    private var shareURL: URL? {
        contentShareURL(origin: resource.readContext.origin(membership: state.connection?.baseURL), publicPath: content?.publicPath)
    }
}

// The opening uses the feed's exact known facts and already decoded poster.
// It offers no mutation controls until the ordinary detail reads supply them.
private struct ContentSummaryArticle: View {
    @Environment(AppState.self) private var state
    let summary: StorySummary
    let readContext: StoryReadContext
    private var source: AccountConnection? { readContext.publicSource?.connection ?? state.connection }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ContentArticleHeader(title: summary.title, authorship: summary.authorship,
                createdAt: summary.createdAt)
                .padding(.horizontal)
            if let media = summary.leadMedia, let source,
               let image = state.postMediaPreview(media, contentID: summary.id, source: source, readContext: readContext) {
                Image(image, scale: 1, label: Text(localized(media.mediaType.hasPrefix("video/") ? "Video" : "Photo")))
                    .resizable().scaledToFit()
                    .accessibilityIdentifier("content-opening-poster")
                if media.mediaType.hasPrefix("image/"),
                   let credit = state.assetMetadata(media.asset.id, ownerAccountID: source.accountID,
                       readContext: readContext)?.photoCredit {
                    NewsPhotoCreditCaption(credit: credit).padding(.horizontal)
                }
            }
            if !summary.excerpt.isEmpty {
                Text(newsMarkdown(summary.excerpt, baseURL: nil)).foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
        .accessibilityIdentifier("content-opening-\(summary.id)")
    }
}

private struct ContentAudienceActions: View {
    let selected: SystemLabel?
    let select: (SystemLabel?) -> Void

    var body: some View {
        Button {
            select(nil)
        } label: {
            audienceLabel(localized("Everyone"), selected: selected == nil)
        }
        Button {
            select(.membersOnly)
        } label: {
            audienceLabel(localized("Members"), selected: selected == .membersOnly)
        }
        Button {
            select(.supportersOnly)
        } label: {
            audienceLabel(
                localized("Supporters and team"), selected: selected == .supportersOnly
            )
        }
        Button {
            select(.teamOnly)
        } label: {
            audienceLabel(localized("Team"), selected: selected == .teamOnly)
        }
    }

    @ViewBuilder
    private func audienceLabel(_ title: String, selected: Bool) -> some View {
        if selected {
            SwiftUI.Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}

private struct ContentArticleHeader: View {
    @Environment(\.contentReadContext) private var readContext
    @Environment(AppState.self) private var state
    let title: String
    let authorship: Authorship
    let createdAt: String?

    private var sourceName: String {
        switch readContext {
        case .membership:
            state.isCommunityContext ? state.connection?.account?.name ?? localized("News")
                : personalSiteTitle(state.connection?.account, in: state)
        case .officialPublic:
            OfficialPostsSource.displayName
        }
    }

    // The inspected News article
    // establishes masthead, headline, byline, then full-width media.
    var body: some View {
        NewsArticleHeader(sourceName: sourceName, title: title,
            sourceIdentifier: "content-article-source", titleIdentifier: "content-article-title") {
            if authorship.hasAuthor {
                Text(localized("By {0}", state.displayName(for: authorship))).font(.subheadline)
            }
            if let date = createdAt?.basstokDate {
                Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ContentArticle: View {
    @Environment(\.contentReadContext) private var readContext
    let content: Story
    let canModerate: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ContentArticleHeader(title: content.title, authorship: content.authorship,
                createdAt: content.createdAt)
                .padding(.horizontal)
            StoryArticleMedia(story: content, fillsArticleWidth: true)

            if readContext.isMembership { ContentTopics(references: content.labels).padding(.horizontal) }

            if content.systemLabels.contains(.repliesPaused) {
                SwiftUI.Label(localized("Replies are paused"), systemImage: "bubble.left")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .padding(.horizontal)
            }
            if canModerate, content.systemLabels.contains(.needsReview) {
                SwiftUI.Label(localized("Awaiting review"), systemImage: "clock.badge.questionmark")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
            }
            if canModerate, content.systemLabels.contains(.hidden) {
                SwiftUI.Label(localized("Hidden"), systemImage: "eye.slash")
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
        }
    }

}

struct CommentBody: View {
    @Environment(\.contentReadContext) private var readContext
    @Environment(AppState.self) private var state
    let comment: Reply
    let canModerate: Bool

    var body: some View {
        CommunityPostBody(text: memberMarkdown(comment.body, baseURL: readContext.origin(membership: state.connection?.baseURL)))
        if canModerate, comment.systemLabels.contains(.needsReview) {
            SwiftUI.Label(localized("Awaiting review"), systemImage: "clock.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if canModerate, comment.systemLabels.contains(.hidden) {
            SwiftUI.Label(localized("Hidden"), systemImage: "eye.slash")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }
}

private struct CommentRow: View {
    @Environment(AppState.self) private var state
    @State private var reportOpening: SafetyReportOpening?
    let comment: Reply
    var parentAuthor: Authorship? = nil
    let depth: Int
    let needsParentContext: Bool
    let contentID: String
    var readContext: StoryReadContext = .membership
    let pending: Bool
    let failed: Bool
    let shareURL: URL?
    let canModerate: Bool
    var canEngage = false
    let showsReplyAction: Bool
    let onReply: () -> Void
    var onEdit: (() -> Void)? = nil
    var onKeepCopy: (() -> Void)? = nil

    var body: some View {
        CommunityCommentRow(name: state.displayName(for: comment.authorship),
                            date: comment.createdAt?.basstokDate, attribution: comment.attribution,
                            depth: depth, parentContext: parentContext,
                            reply: showsReplyAction ? onReply : nil,
                            replyIdentifier: "reply-to-\(comment.id)") {
            if readContext.isMembership {
                MemberProfileButton(name: state.displayName(for: comment.authorship), memberID: comment.authorship.memberID)
            } else {
                MemberAvatar(name: state.displayName(for: comment.authorship))
            }
        } content: {
            CommentBody(comment: comment, canModerate: canModerate)
            if !comment.assets.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(comment.assets, id: \.id) {
                        AttachmentLabel(reference: $0, showsPhotoCredit: true, showsPreviewPhotoCredit: true)
                    }
                }
            }
        } actions: {
            actions
        } footer: {
            if !pending && !failed {
                let target = StoryDestination(contentID: contentID, commentID: comment.id, readContext: readContext)
                CommunityReactionResults(destination: target,
                    summary: state.contentDetails[target.contentResource]?.data?.commentReactions?[comment.id] ?? ReactionSummary())
            }
            if pending { PendingMark(failed: failed) }
            if let shareURL {
                ShareLink(item: shareURL) {
                    SwiftUI.Label(localized("Share comment"), systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
                .accessibilityIdentifier("share-comment-\(comment.id)")
            }
        }
        .accessibilityIdentifier("reply-\(comment.id)")
        .sheet(item: $reportOpening) { SafetyReportForm(opening: $0) }
    }

    private var parentContext: String? {
        guard needsParentContext else { return nil }
        if let parentAuthor { return localized("Replying to {0}", state.displayName(for: parentAuthor)) }
        return localized("Reply to an earlier comment")
    }

    @ViewBuilder private var actions: some View {
        if !pending && !failed {
            let target = StoryDestination(contentID: contentID, commentID: comment.id, readContext: readContext)
            CommunityReactionControl(destination: target,
                summary: state.contentDetails[target.contentResource]?.data?.commentReactions?[comment.id] ?? ReactionSummary(),
                canEngage: canEngage, identifier: "comment-actions-\(comment.id)") {
                    commentActionItems
                }
                .task(id: comment) { await state.loadCommentReactions(target) }
        } else if readContext.isMembership, state.isAuthenticated {
            NewsMoreMenu(identifier: "comment-actions-\(comment.id)") { commentActionItems }
        }
    }

    @ViewBuilder private var commentActionItems: some View {
        if readContext.isMembership, state.isAuthenticated {
            if let onEdit {
                Button("Edit", systemImage: "pencil", action: onEdit)
                    .accessibilityIdentifier("edit-comment-\(comment.id)")
            }
            if let onKeepCopy {
                Button(localized("Keep a personal copy"), systemImage: "doc.on.doc", action: onKeepCopy)
                    .accessibilityIdentifier("keep-personal-copy-reply-\(comment.id)")
            }
            if canModerate {
                Section(localized("Moderation")) {
                    if comment.systemLabels.contains(.needsReview) ||
                        comment.systemLabels.contains(.hidden) {
                        Button(localized("Publish"), systemImage: "checkmark.circle") {
                            Task {
                                await state.replaceCommentModeration(
                                    comment.id,
                                    in: StoryDestination(
                                        contentID: contentID, commentID: nil
                                    ),
                                    with: nil
                                )
                            }
                        }
                    }
                    if !comment.systemLabels.contains(.needsReview) {
                        Button(localized("Send for review"), systemImage: "clock.badge.questionmark") {
                            Task {
                                await state.replaceCommentModeration(
                                    comment.id,
                                    in: StoryDestination(
                                        contentID: contentID, commentID: nil
                                    ),
                                    with: .needsReview
                                )
                            }
                        }
                    }
                    if !comment.systemLabels.contains(.hidden) {
                        Button(localized("Hide"), systemImage: "eye.slash", role: .destructive) {
                            Task {
                                await state.replaceCommentModeration(
                                    comment.id,
                                    in: StoryDestination(
                                        contentID: contentID, commentID: nil
                                    ),
                                    with: .hidden
                                )
                            }
                        }
                    }
                }
                Divider()
            }
            Section(localized("Safety")) {
                Button(localized("Report Reply"), systemImage: "exclamationmark.bubble") {
                    reportOpening = .init(subject: .comment(contentID: contentID, commentID: comment.id),
                        fence: state.presentationPublicationFence())
                }
                if let authorID = comment.authorship.memberID,
                   authorID != state.member?.id {
                    Button(localized("Block Member"), role: .destructive) {
                        guard let accountID = state.connection?.accountID else { return }
                        Task { await state.blockMember(id: MemberIdentity(accountID: accountID, memberID: authorID)) }
                    }
                }
            }
        }
    }

}

private struct SignInToReplyBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button(localized("Recover account to reply")) { state.showsAuthentication = true }
                .buttonStyle(.borderedProminent)
                .tint(.primary)
                .foregroundStyle(.background)
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .accessibilityIdentifier("sign-in-to-reply")
        }
        .background(.bar)
    }
}

private struct ReplyComposer: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let destination: StoryDestination
    @Binding var replyTarget: AppState.CommunityReplyParent?
    @State private var text = ""
    @State private var attachment: UploadAttachment?
    @State private var photoEditing = MediaLibraryEditing()
    @State private var showsFileImporter = false
    @State private var capture: AttachmentCapture?
    @State private var isSending = false
    @State private var editing: AppState.CommunityReplyContext?
    @State private var visible = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let replyTarget {
                let replyName = state.displayName(for: replyTarget.authorship)
                HStack {
                    Text(localized("Replying to {0}", replyName))
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .accessibilityIdentifier("reply-target")
                    Spacer()
                    Button(localized("Cancel"), systemImage: "xmark") { self.replyTarget = nil }
                        .labelStyle(.iconOnly)
                        .accessibilityLabel(localized("Cancel reply"))
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            if let attachment {
                HStack {
                    AttachmentDraftPreview(attachment: attachment) {
                        guard !isSending, self.attachment == attachment else { return }
                        photoEditing.edit(attachment, state: state) { !isSending && self.attachment == attachment }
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
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button { if begin() { photoEditing.choose(state: state) } } label: {
                        SwiftUI.Label(localized("Photo"), systemImage: "photo")
                    }
                    Button {
                        if begin() { showsFileImporter = true }
                    } label: {
                        SwiftUI.Label(localized("File"), systemImage: "doc")
                    }
                    CameraMovieButton(capture: captureSelection)
                    AudioAttachmentButton(capture: captureSelection)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(localized("Add attachment"))

                TextField(
                    "",
                    text: $text,
                    prompt: Text(localized("Reply")).foregroundStyle(Color.primary.opacity(0.72)),
                    axis: .vertical
                )
                    // Keep the reader and exact reply target visible above
                    // the keyboard. Longer text scrolls within this same field.
                    .lineLimit(1 ... (dynamicTypeSize.isAccessibilitySize ? 2 : 5))
                    .focused($isFocused)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityIdentifier("reply-field")

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                }
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel(localized("Send reply"))
                .accessibilityIdentifier("send-reply")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.bar)
        .onAppear { visible = true; resume() }
        .onChange(of: state.personalPresentationScope) {
            if let editing, state.isCurrentCommunityReply(editing) { return }
            editing = nil; text = ""; attachment = nil; replyTarget = nil; isFocused = false
            resume()
        }
        .onChange(of: text) { keep() }
        .onChange(of: attachment) { keep() }
        .onChange(of: replyTarget?.id) { _, target in
            keep()
            if target != nil { isFocused = true }
        }
        .sheet(item: $capture) { kind in
            let admitted = editing
            AttachmentCaptureSheet(kind: kind, scope: stagingScope) { receive($0, admittedUnder: admitted) }
        }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            if photoEditing.selectFile(url, state: state) { return }
            let admitted = editing
            Task { if let value = await loadFile(url) { receive(value, admittedUnder: admitted) } }
        }
        .modifier(AttachmentMediaEditor(editor: photoEditing, scope: stagingScope) { replacement, original in
            guard !isSending, let editing, state.isCurrentCommunityReply(editing) else {
                Task { await state.discardStagedAttachment(replacement, scope: stagingScope) }; return
            }
            if let original {
                guard case .attachment(let expected) = original, attachment == expected else {
                    Task { await state.discardStagedAttachment(replacement, scope: stagingScope) }; return
                }
            }
            replaceMediaAttachment(replacement)
        })
        .onDisappear {
            visible = false
            keep()
        }
    }

    private func resume() {
        guard !isSending else { return }
        let draft = state.communityReply(destination)
        editing = draft?.context; text = draft?.text ?? ""; attachment = draft?.attachment
        replyTarget = draft?.parent
    }

    private func begin() -> Bool {
        if let editing { return state.isCurrentCommunityReply(editing) }
        guard let draft = state.beginCommunityReply(destination) else { return false }
        editing = draft.context
        return true
    }

    private var captureSelection: Binding<AttachmentCapture?> {
        Binding(get: { capture }, set: { value in
            if value == nil || begin() { capture = value }
        })
    }

    private func keep() {
        guard !isSending else { return }
        if editing == nil {
            guard !text.isEmpty || replyTarget != nil || attachment != nil, begin() else { return }
        }
        guard let editing else { return }
        state.keepCommunityReply(editing, text: text, parent: replyTarget, attachment: attachment)
    }

    private var canSend: Bool {
        (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil) && !isSending &&
            editing.map(state.isCurrentCommunityReply) == true
    }

    private func send() {
        guard canSend, let editing, state.submitCommunityReply(editing) else { return }
        let submitted = text
        let submittedAttachment = attachment.map { [$0] } ?? []
        let parentID = replyTarget?.id
        text = ""
        attachment = nil
        replyTarget = nil
        isFocused = false
        isSending = true
        Task {
            guard state.isCommunityReplyScopeCurrent(editing) else {
                // Privacy-only retirement may leave these exact files staged;
                // logout/access cleanup can already have removed them.
                for attachment in submittedAttachment {
                    await state.discardStagedAttachment(attachment, scope: stagingScope,
                        quarantineConnection: editing.scope.read.publication.connection)
                }
                isSending = false; return
            }
            await state.sendComment(
                body: submitted,
                parentID: parentID,
                attachments: submittedAttachment,
                to: destination
            )
            isSending = false
            if visible { resume() }
        }
    }

    private func loadFile(_ url: URL) async -> UploadAttachment? {
        await state.prepareFileAttachment(url, scope: stagingScope)
    }

    private func replaceMediaAttachment(_ replacement: UploadAttachment) {
        let previous = attachment
        attachment = replacement
        keep()
        if let previous, previous.id != replacement.id {
            Task { await state.discardStagedAttachment(previous, scope: stagingScope) }
        }
    }

    private func receive(_ attachment: UploadAttachment, admittedUnder context: AppState.CommunityReplyContext?) {
        guard !isSending, let context, editing == context, state.isCurrentCommunityReply(context) else {
            Task { await state.discardStagedAttachment(attachment, scope: stagingScope) }
            return
        }
        replaceMediaAttachment(attachment)
    }

    private var stagingScope: AttachmentStagingScope {
        .content(destination.contentID)
    }

    private func removeAttachment() {
        guard let attachment else { return }
        self.attachment = nil
        Task {
            await state.discardStagedAttachment(
                attachment, scope: stagingScope
            )
        }
    }
}

// This sheet owns only an
// unsaved text buffer. The exact existing target/session is captured once.
struct PublishedTextEditTarget: Identifiable {
    enum Resource {
        case content(StoryDestination, Story)
        case comment(StoryDestination, Reply)
    }
    let id = UUID()
    let resource: Resource
    let fence: AppState.PresentationPublicationFence

    var destination: StoryDestination {
        switch resource { case .content(let destination, _), .comment(let destination, _): destination }
    }
    var title: String {
        switch resource { case .content(_, let value): value.title; case .comment: "" }
    }
    var body: String {
        switch resource { case .content(_, let value): value.body; case .comment(_, let value): value.body }
    }
    var assets: [CanonicalReference] {
        switch resource { case .content(_, let value): value.assets; case .comment(_, let value): value.assets }
    }
}

struct PublishedTextEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let target: PublishedTextEditTarget
    @State private var title: String
    @State private var text: String
    @State private var saving = false
    @State private var discardChanges = false
    @FocusState private var writing: Bool

    init(target: PublishedTextEditTarget) {
        self.target = target
        _title = State(initialValue: target.title)
        _text = State(initialValue: target.body)
    }
    private var changed: Bool { title != target.title || text != target.body }
    private var current: Bool { state.canPublishPresentation(target.fence) &&
        state.contentDetails[target.destination.contentResource]?.data != nil }
    private var canSave: Bool {
        current && changed && !saving && title.utf8.count <= 1024 && text.utf8.count <= 1024 * 1024 &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
             !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !target.assets.isEmpty)
    }
    var body: some View {
        NavigationStack {
            ChatKeyboardViewport {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if case .content = target.resource {
                            TextField("Title (optional)", text: $title, axis: .vertical)
                                .font(.title.bold()).accessibilityIdentifier("edit-published-title")
                        }
                        PostTextInput(text: $text, focused: $writing, editable: current && !saving,
                            accessibilityID: "edit-published-body", prompt: "Text")
                        ForEach(target.assets, id: \.id) { AttachmentLabel(reference: $0) }
                    }.padding().readableColumn()
                }.scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Edit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if changed { discardChanges = true } else { dismiss() } }
                        .disabled(saving).accessibilityIdentifier("edit-published-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: {
                        if saving { ProgressView().accessibilityLabel("Saving changes") }
                        else { Text("Save").fontWeight(.semibold) }
                    }.disabled(!canSave).accessibilityIdentifier("edit-published-save")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { writing = false }
                }
            }
            .disabled(saving)
            .interactiveDismissDisabled(changed || saving)
            .confirmationDialog("Discard Changes?", isPresented: $discardChanges, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) { }
            }
            .onChange(of: state.presentationPublicationFence()) { _, _ in
                if !current { text = ""; title = ""; dismiss() }
            }
            .onChange(of: current) { _, allowed in
                if !allowed { text = ""; title = ""; dismiss() }
            }
        }
    }
    private func save() {
        guard canSave else { return }
        saving = true; writing = false
        Task {
            let saved: Bool
            switch target.resource {
            case .content(let destination, _):
                saved = await state.editContentText(destination,
                    text: .init(title: title, body: text), admittedUnder: target.fence)
            case .comment(let destination, let comment):
                saved = await state.editCommentText(destination, id: comment.id,
                    text: .init(body: text), admittedUnder: target.fence)
            }
            saving = false
            if saved || !current { dismiss() }
        }
    }
}
