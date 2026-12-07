import Foundation
import Observation


// The ordinary Messages lifecycle owns this admitted projection and does not
// resolve, trust or decrypt a peer as a side effect of opening the inbox.
@MainActor @Observable
final class PrivateMessagingInbox {
    private static let windowSize = 64

    enum Setup {
        case unavailable, ready, existing(PrivateMessagingWire.OwnDevice, replacementAvailable: Bool)
        case credentialUnconfirmed([String]), failed
    }

    private var scope: PersonalPresentation.Scope?
    private var generation = UUID()
    private(set) var setup: Setup?
    private(set) var rows: [PrivateMessagingInboxRow] = []
    private(set) var next: String?
    private(set) var busy = false
    private(set) var listFailed = false
    private(set) var discardedNewer = false

    func isCurrent(in state: AppState) -> Bool {
        scope?.matchesAccountRead(state.personalPresentationScope) == true && state.isAuthenticated && !state.accountPresentationUnavailable &&
            !state.phoneVerificationRequired && !state.isCommunityContext && state.selectedTab == .messages
    }

    func suspend() {
        generation = UUID()
        busy = false
    }

    func reset() {
        generation = UUID()
        scope = nil
        rows = []
        next = nil
        setup = nil
        busy = false
        listFailed = false
        discardedNewer = false
    }

    func load(_ state: AppState, more: Bool = false, retryCredentialSetup: Bool = false,
              replacing: PrivateMessagingWire.OwnDevice? = nil, revoking id: String? = nil) async {
        let scope = state.personalPresentationScope
        if self.scope?.matchesAccountRead(scope) != true {
            reset()
            self.scope = scope
        }
        guard state.isAuthenticated, !state.isCommunityContext, state.selectedTab == .messages,
              !state.phoneVerificationRequired, !state.accountPresentationUnavailable, !busy
        else { return }
        let fence = state.presentationPublicationFence()
        let request = UUID()
        generation = request
        let cursor = more ? next : nil
        if more && cursor == nil { return }
        busy = true
        defer { if generation == request { busy = false } }
        func current() -> Bool {
            generation == request && !Task.isCancelled && state.selectedTab == .messages &&
                scope.matchesAccountRead(state.personalPresentationScope) && state.canPublishPresentation(fence)
        }
        do {
            if retryCredentialSetup || replacing != nil || setup == nil || replacesFailedSetup {
                let result = try await state.enrollPrivateMessaging(retryCredentialSetup: retryCredentialSetup,
                                                                    replacing: replacing, revoking: id)
                guard current() else { return }
                switch result {
                case .none: setup = .unavailable
                case .ready: setup = .ready
                case let .previousInstallation(device, replacementAvailable):
                    setup = .existing(device, replacementAvailable: replacementAvailable)
                }
            }
        } catch let PrivateMessagingSession.Failure.credentialUnconfirmed(ids) {
            if current() { setup = .credentialUnconfirmed(ids) }
        } catch {
            if current() { setup = .failed }
        }
        guard current() else { return }
        do {
            let page = try await state.privateMessagesInbox(cursor: cursor)
            guard current() else { return }
            listFailed = false
            guard let page else {
                rows = []
                next = nil
                discardedNewer = false
                return
            }
            var present = more ? rows : []
            for row in page.encryptedDirect {
                if let index = present.firstIndex(where: { $0.id == row.id }) {
                    guard present[index].peer.identity == row.peer.identity, present[index].peer.jid == row.peer.jid
                    else { throw BasstokTransportError.invalidResponse }
                    present[index] = row
                } else {
                    guard !present.contains(where: { $0.peer.identity == row.peer.identity || $0.peer.jid == row.peer.jid })
                    else { throw BasstokTransportError.invalidResponse }
                    present.append(row)
                }
            }
            if !more { discardedNewer = false }
            if present.count > Self.windowSize {
                present.removeFirst(present.count - Self.windowSize)
                discardedNewer = true
            }
            rows = present
            next = page.nextCursor
        } catch {
            if current() { listFailed = true }
        }
    }

    private var replacesFailedSetup: Bool {
        switch setup {
        case .failed, .unavailable: true
        default: false
        }
    }
}
