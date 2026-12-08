import Foundation
import Observation



@MainActor @Observable
final class ChatEditingBuffers {
    struct Context: Equatable {
        let scope: PersonalPresentation.Scope
        let member: MemberIdentity
        let chatID: ChatLocator
        fileprivate let generation: UUID
    }

    struct PrivateContext: Equatable {
        let scope: PersonalPresentation.Scope
        let member: MemberIdentity
        let conversationID: String
        fileprivate let generation: UUID
    }

    private enum Destination: Equatable {
        case chat(Context)
        case encrypted(PrivateContext)

        var generation: UUID {
            switch self {
            case let .chat(context): context.generation
            case let .encrypted(context): context.generation
            }
        }
    }

    private struct Entry {
        let destination: Destination
        let text: String
        let reply: MessageReplyTarget?
    }

    static let maximumEntries = 8
    static let maximumTextBytes = 16 * 1024
    static let maximumTotalBytes = 64 * 1024
    private var generation = UUID()
    private var entries: [Entry] = []
    // SwiftUI reads drafts while rendering. Recency alone must not invalidate
    // those readers. Edits, eviction and privacy clearing still publish content.
    @ObservationIgnored private var recency: [Destination] = []
    var count: Int { entries.count }
    var bytes: Int { entries.reduce(0) { $0 + $1.text.utf8.count + ($1.reply?.messageID.utf8.count ?? 0) } }

    func context(scope: PersonalPresentation.Scope, member: MemberIdentity, chatID: ChatLocator) -> Context {
        Context(scope: scope, member: member, chatID: chatID, generation: generation)
    }

    func privateContext(scope: PersonalPresentation.Scope, member: MemberIdentity, conversationID: String) -> PrivateContext {
        PrivateContext(scope: scope, member: member, conversationID: conversationID, generation: generation)
    }

    func text(for context: Context) -> String {
        text(for: .chat(context))
    }

    func privateText(for context: PrivateContext) -> String { text(for: .encrypted(context)) }

    private func text(for destination: Destination) -> String {
        guard destination.generation == generation,
              let entry = entries.first(where: { $0.destination == destination }) else { return "" }
        recordUse(destination)
        return entry.text
    }

    private func recordUse(_ destination: Destination) {
        guard recency.last != destination else { return }
        recency.removeAll { $0 == destination }
        recency.append(destination)
    }

    func reply(for context: Context) -> MessageReplyTarget? {
        guard context.generation == generation else { return nil }
        return entries.first { $0.destination == .chat(context) }?.reply
    }

    func store(_ text: String, for context: Context) {
        let selected = reply(for: context)
        store(text.utf8.count > Self.maximumTextBytes && selected != nil ? "" : text, reply: selected, for: .chat(context))
    }

    func storePrivate(_ text: String, for context: PrivateContext) {
        store(text, reply: nil, for: .encrypted(context))
    }

    func selectReply(_ reply: MessageReplyTarget?, for context: Context) {
        store(text(for: context), reply: reply, for: .chat(context))
    }

    private func store(_ text: String, reply: MessageReplyTarget?, for destination: Destination) {
        guard destination.generation == generation, reply?.isValid ?? true else { return }
        entries.removeAll { $0.destination == destination }
        recency.removeAll { $0 == destination }
        guard !text.isEmpty || reply != nil, text.utf8.count <= Self.maximumTextBytes else { return }
        let entryBytes = text.utf8.count + (reply?.messageID.utf8.count ?? 0)
        while !entries.isEmpty && (entries.count >= Self.maximumEntries || bytes + entryBytes > Self.maximumTotalBytes) {
            let oldest = recency.removeFirst()
            entries.removeAll { $0.destination == oldest }
        }
        entries.append(Entry(destination: destination, text: text, reply: reply))
        recordUse(destination)
    }

    func clear() {
        generation = UUID()
        entries = []
        recency = []
    }
}
