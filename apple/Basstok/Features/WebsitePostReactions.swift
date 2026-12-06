import SwiftUI

// Source IDs and labels remain
// source-owned. This type cannot be used as a native ReactionKind.
struct XenForoReactionID: Codable, Hashable, Sendable {
    let value: String
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["value"],
              let key = WebsiteReplyKey(stringValue: "value") else { throw BasstokTransportError.invalidResponse }
        value = try raw.decode(String.self, forKey: key)
        guard validXenForoID(value) else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoReactionChoice: Decodable, Sendable {
    let reaction: XenForoReactionID
    let label: String
    private enum Key: String, CodingKey { case reaction, label }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["reaction", "label"] else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Key.self)
        reaction = try fields.decode(XenForoReactionID.self, forKey: .reaction)
        label = try fields.decode(String.self, forKey: .label)
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, label.utf8.count <= 256,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoPostReactionAvailability: Decodable, Sendable {
    let choices: [XenForoReactionChoice]
    let member_reaction: XenForoReactionID?
    private enum Key: String, CodingKey { case choices, member_reaction }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        guard keys.contains("choices"), keys.isSubset(of: ["choices", "member_reaction"]) else { throw BasstokTransportError.invalidResponse }
        let fields = try decoder.container(keyedBy: Key.self)
        choices = try fields.decode([XenForoReactionChoice].self, forKey: .choices)
        member_reaction = try fields.decodeIfPresent(XenForoReactionID.self, forKey: .member_reaction)
        guard !choices.isEmpty, choices.count <= 64, Set(choices.map(\.reaction)).count == choices.count,
              member_reaction.map({ reaction in choices.contains { $0.reaction == reaction } }) ?? true else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoPostReactionInput: Encodable, Sendable {
    let generation: String
    let thread: XenForoThreadID
    let post: XenForoPostID
    let url: String
    let source_name: String
    let reaction: XenForoReactionID?
    let expected_reaction: XenForoReactionID?
    let consent_version = "website-server-post-reaction-1"
}
enum XenForoPostReactionFailure: String, Decodable, Sendable {
    case unavailable, unsupported, sourceRejected = "source_rejected", stateChanged = "state_changed"
}
enum WebsitePostReactionStatus: Decodable, Sendable {
    case notChanged(XenForoPostReactionFailure)
    case confirmed(XenForoThreadID, XenForoPostID, XenForoReactionID?)
    case unconfirmed
    private enum Key: String, CodingKey { case state, failure, thread, post, member_reaction }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let fields = try decoder.container(keyedBy: Key.self)
        switch try fields.decode(String.self, forKey: .state) {
        case "not_changed" where keys == ["state", "failure"]:
            self = .notChanged(try fields.decode(XenForoPostReactionFailure.self, forKey: .failure))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        case "confirmed" where keys.isSuperset(of: ["state", "thread", "post"]) && keys.isSubset(of: ["state", "thread", "post", "member_reaction"]):
            for key in ["thread", "post"] {
                let child = try raw.superDecoder(forKey: WebsiteReplyKey(stringValue: key)!).container(keyedBy: WebsiteReplyKey.self)
                guard Set(child.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
            }
            let thread = try fields.decode(XenForoThreadID.self, forKey: .thread)
            let post = try fields.decode(XenForoPostID.self, forKey: .post)
            guard validXenForoID(thread.value), post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))) else { throw BasstokTransportError.invalidResponse }
            self = .confirmed(thread, post, try fields.decodeIfPresent(XenForoReactionID.self, forKey: .member_reaction))
        default: throw BasstokTransportError.invalidResponse
        }
    }
}

// The ordinary reader's current session owns the action. A pending selection
// is presentation only; the existing page read reconciles it without replaying
// XenForo's toggle or claiming that an unknown response succeeded.
struct WebsitePostReactionControl<Actions: View>: View {
    private struct Submission {
        let id = UUID()
        let input: XenForoPostReactionInput
        let context: WebsiteReaderContext
        let link: LinkedWebsite
        let canRebase: Bool

        func rebased(to expected: XenForoReactionID?) -> Self {
            .init(input: .init(generation: input.generation, thread: input.thread, post: input.post,
                url: input.url, source_name: input.source_name, reaction: input.reaction, expected_reaction: expected),
                context: context, link: link, canRebase: false)
        }
    }
    @Environment(AppState.self) private var state
    let link: LinkedWebsite
    let thread: XenForoThreadID
    let post: XenForoPostID
    let url: String
    let available: XenForoPostReactionAvailability
    let enabled: Bool
    let readIdentity: UUID
    let refresh: () -> Void
    @ViewBuilder var actions: () -> Actions
    @State private var submission: Submission?
    @State private var startedSubmission: UUID?
    @State private var submitting = false
    @State private var outcome: WebsitePostReactionStatus?

    private var currentReaction: XenForoReactionID? {
        if let submission, submitting || needsRead { return submission.input.reaction }
        if case .confirmed(_, _, let reaction)? = outcome { return reaction }
        return available.member_reaction
    }
    private var currentLabel: String {
        available.choices.first { $0.reaction == currentReaction }?.label ?? localized("React")
    }
    private var needsRead: Bool {
        guard submission != nil else { return false }
        if case .unconfirmed? = outcome { return true }
        if case .notChanged(.stateChanged)? = outcome { return true }
        return false
    }
    private var accessibilityState: String {
        let pending = submitting || needsRead ? localized("Pending") : ""
        return pending
    }
    var body: some View {
        NewsMoreMenu(identifier: "website-post-react-" + post.value) {
            actions()
            Menu(localized("React")) {
                ForEach(available.choices, id: \.reaction) { choice in
                    Button { change(choice.reaction) } label: {
                        if choice.reaction == currentReaction { SwiftUI.Label(choice.label, systemImage: "checkmark") }
                        else { Text(choice.label) }
                    }
                    .accessibilityIdentifier("website-post-reaction-" + post.value + "-" + choice.reaction.value)
                }
                if currentReaction != nil {
                    Button(localized("Remove reaction"), systemImage: "minus.circle") { change(nil) }
                        .accessibilityIdentifier("website-post-reaction-remove-" + post.value)
                }
            }
            .disabled(!enabled || submitting || needsRead)
            .accessibilityIdentifier("website-post-reactions-" + post.value)
            if !submitting, !needsRead, case .notChanged? = outcome {
                Text(outcomeMessage)
            }
        }
        .accessibilityValue([currentLabel, accessibilityState].filter { !$0.isEmpty }.joined(separator: " "))
        .task(id: submission?.id) {
            guard let submission, startedSubmission != submission.id else { return }
            // A returning view must never execute the same source toggle twice.
            startedSubmission = submission.id
            let result: WebsitePostReactionStatus
            do {
                result = try await state.withWebsiteReaderSession(admittedUnder: submission.context) { api in
                    try await api.setWebsitePostReaction(submission.link, input: submission.input)
                }
            } catch {
                if let error = error as? BasstokAPIError, [401, 403, 404].contains(error.status) {
                    result = .notChanged(.unavailable)
                } else { result = .unconfirmed }
            }
            guard !Task.isCancelled, self.submission?.id == submission.id,
                  submission.context.permitsPublication(in: state) else { return }
            outcome = result; submitting = false
            refresh()
        }
        .onChange(of: readIdentity) {
            // Only an accepted fresh page changes this identity. A failed
            // refresh leaves the optimistic selection pending and cannot admit
            // another toggle. A real rejection remains visible after a read.
            guard !submitting else { return }
            if case .notChanged(.stateChanged)? = outcome, let submission {
                // This closed result is returned before the source POST. The
                // original deliberate choice may use one fresh expected state;
                // unknown completion can never reach this branch.
                if available.member_reaction != submission.input.reaction, submission.canRebase,
                   enabled, submission.link == link, submission.context.permitsPublication(in: state),
                   submission.input.reaction.map({ desired in available.choices.contains { $0.reaction == desired } }) ?? true {
                    outcome = nil; submitting = true
                    self.submission = submission.rebased(to: available.member_reaction)
                    return
                }
                self.submission = nil; outcome = nil
                return
            }
            submission = nil
            if case .notChanged? = outcome { return }
            outcome = nil
        }
        .onDisappear {
            if submitting { submitting = false; outcome = .unconfirmed }
            else if case .notChanged(.stateChanged)? = outcome { submission = nil; outcome = nil }
        }
    }
    private var outcomeMessage: String {
        switch outcome {
        case .notChanged(.sourceRejected)?: localized("The website didn’t accept this reaction.")
        default: localized("Reactions aren’t available for this post.")
        }
    }
    private func change(_ reaction: XenForoReactionID?) {
        let admitted = WebsiteReaderContext(state: state)
        guard enabled, !submitting, !needsRead, admitted.permitsPublication(in: state),
              link.hasSavedWebsiteSession, let sourceName = link.source_name else { return }
        let expected = currentReaction
        outcome = nil
        submitting = true
        submission = Submission(input: .init(generation: link.generation, thread: thread, post: post,
            url: url, source_name: sourceName, reaction: reaction, expected_reaction: expected), context: admitted,
            link: link, canRebase: true)
    }
}

