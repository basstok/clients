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

    private struct Entry {
        let context: Context
        let text: String
        let reply: MessageReplyTarget?
    }

    static let maximumEntries = 8
    static let maximumTextBytes = 16 * 1024
    static let maximumTotalBytes = 64 * 1024
    private var generation = UUID()
    private var entries: [Entry] = []
    var count: Int { entries.count }
    var bytes: Int { entries.reduce(0) { $0 + $1.text.utf8.count + ($1.reply?.messageID.utf8.count ?? 0) } }

    func context(scope: PersonalPresentation.Scope, member: MemberIdentity, chatID: ChatLocator) -> Context {
        Context(scope: scope, member: member, chatID: chatID, generation: generation)
    }

    func text(for context: Context) -> String {
        guard context.generation == generation,
              let index = entries.firstIndex(where: { $0.context == context }) else { return "" }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.text
    }

    func reply(for context: Context) -> MessageReplyTarget? {
        guard context.generation == generation else { return nil }
        return entries.first { $0.context == context }?.reply
    }

    func store(_ text: String, for context: Context) {
        let selected = reply(for: context)
        store(text.utf8.count > Self.maximumTextBytes && selected != nil ? "" : text, reply: selected, for: context)
    }

    func selectReply(_ reply: MessageReplyTarget?, for context: Context) {
        store(text(for: context), reply: reply, for: context)
    }

    private func store(_ text: String, reply: MessageReplyTarget?, for context: Context) {
        guard context.generation == generation, reply?.isValid ?? true else { return }
        entries.removeAll { $0.context == context }
        guard !text.isEmpty || reply != nil, text.utf8.count <= Self.maximumTextBytes else { return }
        let entryBytes = text.utf8.count + (reply?.messageID.utf8.count ?? 0)
        while !entries.isEmpty && (entries.count >= Self.maximumEntries ||
            bytes + entryBytes > Self.maximumTotalBytes) { entries.removeFirst() }
        entries.append(Entry(context: context, text: text, reply: reply))
    }

    func clear() {
        generation = UUID()
        entries = []
    }
}
