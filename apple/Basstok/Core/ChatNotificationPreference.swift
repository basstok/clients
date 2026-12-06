import Foundation
import Observation


struct ChatNotificationPreference: Codable, Equatable, Sendable {
    let muted: Bool
    init(muted: Bool) { self.muted = muted }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    private enum CodingKeys: String, CodingKey { case muted }

    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: Key.self)
        guard keys.allKeys.map(\.stringValue) == ["muted"] else { throw BasstokTransportError.invalidResponse }
        muted = try decoder.container(keyedBy: CodingKeys.self).decode(Bool.self, forKey: .muted)
    }
}


@MainActor @Observable
final class ChatAlertsPresentation {
    private struct Context: Equatable {
        let scope: PersonalPresentation.Scope
        let chatID: ChatLocator
        let tab: AppTab
    }
    private var context: Context?
    private var generation = UUID()
    private var confirmed: Bool?
    private var proposed: Bool?
    private var operation: Task<Void, Never>?
    private(set) var busy = false
    private(set) var failed = false

    func clear() {
        generation = UUID()
        operation?.cancel(); operation = nil
        context = nil; confirmed = nil; proposed = nil
        busy = false; failed = false
    }

    private func current(_ state: AppState, chatID: ChatLocator, generation: UUID) -> Bool {
        self.generation == generation && context == Context(scope: state.personalPresentationScope,
            chatID: chatID, tab: state.selectedTab) && state.canReadChatNotificationPreference(chatID)
    }

    func muted(in state: AppState, chatID: ChatLocator) -> Bool? {
        current(state, chatID: chatID, generation: generation) ? proposed ?? confirmed : nil
    }

    func load(state: AppState, chatID: ChatLocator) async {
        clear()
        guard state.canReadChatNotificationPreference(chatID), !Task.isCancelled else { return }
        context = Context(scope: state.personalPresentationScope, chatID: chatID, tab: state.selectedTab)
        let attempt = generation
        busy = true
        let task = Task {
            defer { if generation == attempt { busy = false } }
            do {
                let result = try await state.chatNotificationPreference(chatID: chatID)
                guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                confirmed = result.muted; busy = false
            } catch {
                guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                busy = false; failed = true
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func setMuted(_ muted: Bool, state: AppState, chatID: ChatLocator) {
        guard !busy, let confirmed, confirmed != muted,
              current(state, chatID: chatID, generation: generation) else { return }
        let attempt = generation
        proposed = muted; busy = true; failed = false
        operation = Task {
            defer { if generation == attempt { busy = false } }
            do {
                let result = try await state.chatNotificationPreference(chatID: chatID, muted: muted)
                guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                self.confirmed = result.muted; proposed = nil; busy = false
            } catch {
                guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                proposed = nil; failed = true
                if let denial = error as? BasstokAPIError, [401, 403, 404].contains(denial.status) {
                    self.confirmed = nil; busy = false
                    return
                }
                do {
                    let result = try await state.chatNotificationPreference(chatID: chatID)
                    guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                    self.confirmed = result.muted; failed = result.muted != muted
                } catch {
                    guard !Task.isCancelled, current(state, chatID: chatID, generation: attempt) else { return }
                    self.confirmed = nil
                }
                busy = false
            }
        }
    }
}
