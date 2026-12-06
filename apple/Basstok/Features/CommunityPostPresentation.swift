import SwiftUI
import Observation

@MainActor @Observable
final class CommunityPostComposer {

    // Disposable writing state, never a PendingContentDraft or publication intent.
    struct Values: Equatable, Sendable {
        var title = ""
        var body = ""
        var showsTitle = false
        var labelIDs: Set<String> = []
        var audience: SystemLabel?
        var attachments: [UploadAttachment] = []
        var hasWork: Bool { !title.isEmpty || !body.isEmpty || !attachments.isEmpty }
        var fitsBuffer: Bool {
            title.utf8.count <= 4096 && body.utf8.count <= 1024 * 1024 && labelIDs.count <= 100 &&
                attachments.count <= 8 && attachments.reduce(0) { $0 + ($1.data?.count ?? 0) } <= 32 * 1024 * 1024 &&
                Set(attachments.map(\.id)).count == attachments.count
        }
    }

    struct Admission: Equatable {
        let bufferID: UUID
        let id: UUID
        let source: AccountConnection
        let owner: MemberIdentity
        let memberName: String
        let scope: PersonalPresentation.Scope
        let attachmentsAvailable: Bool
    }

    struct AccountSwitch: Equatable {
        let admission: Admission
        let leavingScope: PersonalPresentation.Scope
        let leavingToken: String
    }

    enum Phase: Equatable {
        case editing, dismissing, kept, switching(UUID, AccountSwitch), invalidated
    }

    struct Draft {
        let admission: Admission
        let token: String
        var values: Values
        fileprivate(set) var phase: Phase = .editing

        var id: UUID { admission.bufferID }
        var owner: MemberIdentity { admission.owner }
        var source: AccountConnection { admission.source }
        var isEditing: Bool { phase == .editing || phase == .dismissing }
    }

    private enum OtherSheet {
        case personal
        case submitted(Admission)
    }

    private(set) var draft: Draft?
    private var otherSheet: OtherSheet?
    @ObservationIgnored private var disposal: (bufferID: UUID, operationID: UUID)?

    var admission: Admission? {
        guard let draft, draft.isEditing else { return nil }
        return draft.admission
    }

    var isPresented: Bool { draft?.phase == .editing || otherSheet != nil }

    func wasSubmitted(_ admission: Admission) -> Bool {
        if case let .submitted(owner) = otherSheet { return owner == admission }
        return false
    }

    func presentPersonal() {
        guard admission == nil else { return }
        otherSheet = .personal
    }

    func present(_ admission: Admission, token: String, values: Values) {
        otherSheet = nil
        draft = Draft(admission: admission, token: token, values: values)
    }

    func dismissSheet() {
        otherSheet = nil
        if draft?.phase == .editing { draft?.phase = .dismissing }
    }

    func matches(_ previous: Draft?) -> Bool {
        draft?.admission == previous?.admission && draft?.phase == previous?.phase
    }

    func isLastEditor(_ admission: Admission) -> Bool { draft?.admission == admission }

    func updateValues(_ values: Values) { draft?.values = values }

    func protectAttachments(_ attachments: [UploadAttachment]) { draft?.values.attachments = attachments }

    func removeAttachment(_ attachment: UploadAttachment) { draft?.values.attachments.removeAll { $0 == attachment } }

    func keep(_ values: Values) {
        draft?.values = values
        draft?.phase = .kept
    }

    func handOffSubmission(from admission: Admission) {
        guard self.admission == admission else { return }
        let presenting = isPresented
        draft = nil
        if presenting { otherSheet = .submitted(admission) }
    }

    func invalidate(stagedAttachments: [UploadAttachment]) -> UUID? {
        if case .submitted = otherSheet { otherSheet = nil }
        guard let draft, draft.phase != .invalidated else { return nil }
        if draft.isEditing { self.draft?.values.attachments = stagedAttachments }
        self.draft?.phase = .invalidated
        return draft.id
    }

    func protects(_ attachment: UploadAttachment) -> Bool {
        guard let draft, draft.phase != .invalidated else { return false }
        return draft.values.attachments.contains(attachment)
    }

    func dispose(_ id: UUID, assets: PendingAssetStore,
                 removed: ([UploadAttachment]) -> Void,
                 failed: (Draft) -> Void) async -> Bool {
        guard let draft, draft.id == id, draft.phase == .invalidated,
              disposal?.bufferID != id else { return false }
        let operation = UUID()
        disposal = (id, operation)
        defer { if disposal?.operationID == operation { disposal = nil } }
        let attachments = draft.values.attachments
        let didRemove = await assets.remove(attachments)
        guard matches(draft), disposal?.operationID == operation else { return false }
        guard didRemove else { failed(draft); return false }
        removed(attachments)
        self.draft = nil
        return true
    }

    func finishSweep(of id: UUID?) {
        if draft?.id == id, draft?.phase == .invalidated { draft = nil }
    }

    func beginSwitch(_ permit: AccountSwitch, attempt: UUID) -> Bool {
        guard draft?.admission == permit.admission, draft?.phase == .kept else { return false }
        draft?.phase = .switching(attempt, permit)
        return true
    }

    func finishSwitch(_ permit: AccountSwitch?, attempt: UUID) {
        guard let permit, activeSwitch(attempt: attempt) == permit else { return }
        draft?.phase = .kept
    }

    func activeSwitch(attempt: UUID) -> AccountSwitch? {
        guard case let .switching(active, permit) = draft?.phase, active == attempt else { return nil }
        return permit
    }
}


// One discovery row for native posts and connected discussions. The caller
// supplies its exact destination, author image and supported metadata.
struct CommunityDiscoveryRow<Leading: View, Metadata: View>: View {
    let title: String
    var preview: String? = nil
    var previewLineLimit: Int? = 3
    var titleIdentifier = ""
    var previewIdentifier = ""
    var showsDisclosure = false
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var metadata: () -> Metadata

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leading()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier(titleIdentifier)
                if let preview, !preview.isEmpty {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(previewLineLimit)
                        .accessibilityIdentifier(previewIdentifier)
                }
                metadata()
            }
            if showsDisclosure {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(.vertical, preview == nil ? 0 : 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
    }
}

struct CommunitySignedInRow<Avatar: View>: View {
    let name: String
    @ViewBuilder var avatar: () -> Avatar

    var body: some View {
        HStack(spacing: 12) {
            avatar()
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(localized("Signed in")).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}



// Presentation only. Callers retain their exact resource, profile, attachments,
// draft and actions. A quote is not a parent relationship.
struct CommunityPostAuthor<Profile: View>: View {
    let name: String
    let date: Date?
    var attribution: String? = nil
    @ViewBuilder var profile: () -> Profile

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            profile().frame(width: 44, height: 44)
            AuthorLine(name: name, date: date, attribution: attribution)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct CommunityPostBody: View {
    let text: AttributedString
    var headingLevel: Int? = nil

    private var font: Font {
        switch headingLevel {
        case .some(1): .title.weight(.semibold)
        case .some(2): .title2.weight(.semibold)
        case .some: .headline
        case nil: .body
        }
    }

    // Source markup may surround the authored text with blank lines. Preserve
    // its internal spacing and attributes without turning those edges into
    // empty layout before the shared Reply control.
    private var displayedText: AttributedString {
        let characters = text.characters
        guard let first = characters.firstIndex(where: { !$0.isWhitespace }),
              let last = characters.lastIndex(where: { !$0.isWhitespace }) else { return AttributedString() }
        return AttributedString(text[first..<characters.index(after: last)])
    }

    var body: some View {
        Text(displayedText).font(font)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .textSelection(.enabled)
            .accessibilityAddTraits(headingLevel == nil ? [] : .isHeader)
    }
}

// The same comment row at every depth. Only actual parent relationships may
// indent it; source-specific capabilities supply the same Reply affordance.
struct CommunityCommentRow<Profile: View, Content: View, Actions: View, Footer: View>: View {
    let name: String
    let date: Date?
    var attribution: String? = nil
    var depth = 0
    var parentContext: String? = nil
    var openProfile: (() -> Void)? = nil
    var profileIdentifier = ""
    var reply: (() -> Void)? = nil
    var replyEnabled = true
    var replyIdentifier = ""
    var replyAccessibilityLabel = localized("Reply")
    @ViewBuilder var profile: () -> Profile
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if let openProfile {
                    Button(action: openProfile) {
                        CommunityPostAuthor(name: name, date: date, attribution: attribution, profile: profile)
                    }.buttonStyle(.plain).accessibilityIdentifier(profileIdentifier)
                } else {
                    CommunityPostAuthor(name: name, date: date, attribution: attribution, profile: profile)
                }
                actions()
            }
            if let parentContext {
                Text(parentContext).font(.caption).foregroundStyle(.secondary)
            }
            content()
            HStack(spacing: 16) {
                if let reply {
                    Button(action: reply) {
                        Text(localized("Reply")).font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!replyEnabled)
                    .accessibilityLabel(replyAccessibilityLabel)
                    .accessibilityIdentifier(replyIdentifier)
                }
                footer()
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 4)
        .padding(.horizontal)
        .overlay(alignment: .leading) {
            if depth > 0 {
                Rectangle().fill(Color.secondary.opacity(0.25))
                    .frame(width: 2).padding(.vertical, 8)
            }
        }
        .padding(.leading, CGFloat(min(max(depth, 0), 3)) * 16)
        .accessibilityElement(children: .contain)
    }
}

extension ReactionKind {
    var symbol: String {
        switch self {
        case .like: "hand.thumbsup"
        case .love: "heart"
        case .celebrate: "party.popper"
        case .insightful: "lightbulb"
        }
    }
}


// One native reaction control for the exact Content or Comment Engagement target.
struct CommunityReactionControl<Actions: View>: View {
    @Environment(AppState.self) private var state
    let destination: StoryDestination
    let summary: ReactionSummary
    let canEngage: Bool
    let identifier: String
    @ViewBuilder var actions: () -> Actions
    @State private var saving = false

    var body: some View {
        NewsMoreMenu(identifier: identifier) {
            actions()
            Menu(localized("React")) {
                ForEach(ReactionKind.allCases, id: \.self) { kind in
                    Button { changeReaction(kind) } label: {
                        if kind == summary.memberReaction { SwiftUI.Label(localized(kind.rawValue), systemImage: "checkmark") }
                        else { Text(localized(kind.rawValue)) }
                    }
                        .accessibilityIdentifier(destination.commentID.map { "comment-reaction-" + $0 + "-" + kind.rawValue.lowercased() } ?? "reaction-\(kind.rawValue.lowercased())")
                }
                if summary.memberReaction != nil {
                    Button(localized("Remove reaction"), systemImage: "minus.circle") { changeReaction(nil) }
                }
            }
            .accessibilityIdentifier(destination.commentID.map { "comment-react-" + $0 } ?? "content-react")
            .disabled(saving || (state.isAuthenticated && !canEngage))
        }
        .accessibilityValue(localized(summary.memberReaction?.rawValue ?? "React"))
    }

    private func changeReaction(_ kind: ReactionKind?) {
        guard state.isAuthenticated else { state.showsAuthentication = true; return }
        saving = true
        Task {
            await state.setReaction(destination, kind: kind)
            saving = false
        }
    }
}

struct CommunityReactionResults: View {
    let destination: StoryDestination
    let summary: ReactionSummary

    var body: some View {
            if summary.totalCount > 0 {
                DisclosureGroup {
                    VStack(spacing: 12) {
                        ForEach(ReactionKind.allCases, id: \.self) { kind in
                            let count = summary.count(kind)
                            let fraction = Double(count) / Double(summary.totalCount)
                            LabeledContent {
                                Text("\(count) · \(fraction, format: .percent.precision(.fractionLength(0)))")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            } label: {
                                SwiftUI.Label(localized(kind.rawValue), systemImage: kind.symbol)
                            }
                        }
                    }.font(.subheadline).padding(.top, 12)
                        .fixedSize(horizontal: false, vertical: true)
                } label: {
                    Text(localized("Reactions: {0}", summary.totalCount))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier(destination.commentID.map { "comment-reaction-results-" + $0 } ?? "reaction-results")
            }
    }
}
