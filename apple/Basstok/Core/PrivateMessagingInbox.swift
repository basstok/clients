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
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryBackupTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryBackupPending = false
    @ObservationIgnored private var recoveryBackupForeground = false
    @ObservationIgnored private var keychainRecoveryFinished = false
    private(set) var setup: Setup?
    private(set) var rows: [PrivateMessagingInboxRow] = []
    private(set) var next: String?
    private(set) var busy = false
    private(set) var listFailed = false
    private(set) var discardedNewer = false
    private(set) var rooms: [PrivateMessagingRoom] = []
    private(set) var roomNext: String?
    private(set) var roomFailed = false
    private(set) var roomBusy = false
    private(set) var roomsSupported = false
    private var roomGeneration = UUID()
    private(set) var recoverySupported = false
    private(set) var recoveryOffer: PrivateMessagingRecovery.Head?

    func isCurrent(in state: AppState) -> Bool {
        scope?.matchesAccountRead(state.personalPresentationScope) == true && state.isAuthenticated && !state.accountPresentationUnavailable &&
            !state.phoneVerificationRequired && !state.isCommunityContext && state.selectedTab == .messages
    }

    func permitsRooms(in state: AppState) -> Bool {
        roomsSupported && scope?.matchesAccountRead(state.personalPresentationScope) == true &&
            state.isAuthenticated && !state.isCommunityContext && !state.accountPresentationUnavailable &&
            !state.phoneVerificationRequired
    }

    func suspend() {
        generation = UUID()
        roomGeneration = UUID()
        busy = false
        roomBusy = false
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    func reset() {
        suspend()
        suspendRecoveryBackup()
        scope = nil
        keychainRecoveryFinished = false
        rows = []
        next = nil
        setup = nil
        busy = false
        listFailed = false
        discardedNewer = false
        rooms = []
        roomNext = nil
        roomFailed = false
        roomsSupported = false
        recoverySupported = false
        recoveryOffer = nil
    }

    func hideRecoveryOffer() {
        recoveryOffer = nil
    }

    func suspendRecoveryBackup() {
        recoveryBackupTask?.cancel()
        recoveryBackupTask = nil
        recoveryBackupPending = false
    }

    func setRecoveryBackupForeground(_ foreground: Bool, in state: AppState) {
        recoveryBackupForeground = foreground
        if foreground {
            if state.isAuthenticated { scheduleRecoveryBackup(in: state) }
        } else {
            suspendRecoveryBackup()
        }
    }

    func scheduleRecoveryBackup(in state: AppState) {
        guard recoveryBackupForeground else { return }
        recoveryBackupPending = true
        guard recoveryBackupTask == nil else { return }
        let fence = state.presentationPublicationFence()
        recoveryBackupTask = Task(priority: .utility) { [weak self, weak state] in
            defer { if !Task.isCancelled { self?.recoveryBackupTask = nil } }
            guard let state, let self else { return }
            var waits = 0
            while self.recoveryBackupPending && !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(waits == 0 ? 1 : 5))
                    guard state.canPublishPresentation(fence) else { return }
                    self.recoveryBackupPending = false
                    if try await state.automaticPrivateMessagingStep(admittedUnder: fence) == .more {
                        self.recoveryBackupPending = true
                    }
                    waits = 0
                } catch let error as BasstokAPIError where error.status == 429 || error.retryable ||
                               (error.status == 409 && error.code == "update_in_progress") {
                    guard (error.retryAfter ?? 0) <= 5 else { return }
                    waits += 1
                    guard waits <= 2 else { return }
                    self.recoveryBackupPending = true
                } catch {
                    // Ordinary Messages remains ready. The next admitted activity can resume the exact stage.
                    return
                }
            }
        }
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
        func current() -> Bool {
            generation == request && !Task.isCancelled && state.selectedTab == .messages &&
                scope.matchesAccountRead(state.personalPresentationScope) && state.canPublishPresentation(fence)
        }
        var resumeRecovery = false
        defer {
            if generation == request { busy = false }
            if resumeRecovery, current() { resumeKeychainRecovery(state, scope: scope, admittedUnder: fence) }
        }
        if !more, replacing == nil, !retryCredentialSetup, recoveryTask == nil, !keychainRecoveryFinished {
            let progress = try? await state.restorePrivateMessagingFromKeychain()
            guard current() else { return }
            keychainRecoveryFinished = progress == .complete
            resumeRecovery = progress == .more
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
            let result = try await state.privateMessagesInbox(cursor: cursor)
            guard current() else { return }
            listFailed = false
            recoverySupported = result?.recoverySupported == true
            roomsSupported = result?.roomsSupported == true
            if !roomsSupported {
                rooms = []
                roomNext = nil
                roomFailed = false
            }
            if !recoverySupported { recoveryOffer = nil }
            guard let page = result?.page else {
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
            if !more, recoverySupported, !present.isEmpty, case .ready = setup {
                let offer = try? await state.privateMessagingRecoveryOffer()
                if current() { recoveryOffer = offer }
            }
            if !more, roomsSupported, current() { await loadRooms(state) }
        } catch {
            if current() { listFailed = true }
        }
    }

    func loadRooms(_ state: AppState, more: Bool = false) async {
        guard isCurrent(in: state), roomsSupported, !roomBusy, !more || roomNext != nil else { return }
        let request = UUID()
        roomGeneration = request
        let fence = state.presentationPublicationFence()
        roomBusy = true
        defer { if roomGeneration == request { roomBusy = false } }
        let cursor = more ? roomNext : nil
        func current() -> Bool {
            roomGeneration == request && isCurrent(in: state) && state.canPublishPresentation(fence) && !Task.isCancelled
        }
        do {
            let page = try await state.privateMessagesRooms(cursor: cursor)
            guard current() else { return }
            var present = more ? rooms : []
            for room in page?.items ?? [] {
                if let index = present.firstIndex(where: { $0.id == room.id }) { present[index] = room }
                else { present.append(room) }
            }
            if present.count > Self.windowSize { present.removeFirst(present.count - Self.windowSize) }
            rooms = present
            roomNext = page?.nextCursor
            roomFailed = false
        } catch {
            guard current() else { return }
            if let failure = error as? BasstokAPIError, failure.status == 401 || failure.status == 403 {
                rooms = []
                roomNext = nil
            }
            roomFailed = true
        }
    }

    private func resumeKeychainRecovery(_ state: AppState, scope: PersonalPresentation.Scope,
                                        admittedUnder fence: AppState.PresentationPublicationFence) {
        recoveryTask = Task { [weak self, weak state] in
            defer { if !Task.isCancelled { self?.recoveryTask = nil } }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard let state, self?.isCurrent(in: state) == true,
                          scope.matchesAccountRead(state.personalPresentationScope), state.canPublishPresentation(fence)
                    else { return }
                    let progress = try await state.restorePrivateMessagingFromKeychain()
                    guard scope.matchesAccountRead(state.personalPresentationScope),
                          state.canPublishPresentation(fence), !Task.isCancelled else { return }
                    if progress != .more {
                        self?.keychainRecoveryFinished = progress == .complete
                        return
                    }
                }
            } catch {
                // The owner can resume from the authenticated local position on the next open.
            }
        }
    }

    private var replacesFailedSetup: Bool {
        switch setup {
        case .failed, .unavailable: true
        default: false
        }
    }
}
