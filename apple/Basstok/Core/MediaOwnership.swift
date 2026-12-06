import Foundation
import Observation


@MainActor @Observable
final class MediaOwnership {
    static let shared = MediaOwnership()

    enum Kind: Sendable, Equatable { case webRTC, phone, localAudio }

    struct Lease: Equatable, Sendable {
        fileprivate let id: UUID
        let kind: Kind
    }

    struct Generation: Equatable, Sendable {
        private let id = UUID()
        fileprivate init() {}
    }

    enum AdmissionError: LocalizedError {
        case busy
        var errorDescription: String? { localized("End the current call before answering or starting another.") }
    }

    // Calls reserve their successor before synchronous track/file interruption.
    // Native local-session transitions remain owned here until actual completion.
    private enum Holder {
        case call(Lease)
        case localAudio(Lease, interruptible: Bool, interrupt: @MainActor () -> Void)
        var lease: Lease {
            switch self { case .call(let value), .localAudio(let value, _, _): value }
        }
    }
    private var holder: Holder?
    @MainActor private final class LocalSession {
        let lease: Lease
        let deactivate: @MainActor () async throws -> Void
        let cleanupFailed: @MainActor () -> Void
        enum State: Equatable { case active, handoff, deactivateRequested }
        var state = State.active
        init(lease: Lease, deactivate: @escaping @MainActor () async throws -> Void,
             cleanupFailed: @escaping @MainActor () -> Void) {
            self.lease = lease; self.deactivate = deactivate; self.cleanupFailed = cleanupFailed
        }
    }
    private var localSession: LocalSession?
    private var transition: (id: UUID, work: Task<Void, Error>)?
    var owner: Lease? { holder?.lease }
    private(set) var generation = Generation()

    enum LocalAudioError: LocalizedError {
        case callInProgress, recordingInProgress
        var errorDescription: String? {
            switch self {
            case .callInProgress: localized("Recording and preview are unavailable during a call.")
            case .recordingInProgress: localized("Finish or cancel the current recording first.")
            }
        }
    }

    func acquireLocalAudio(interruptible: Bool = false, interrupt: @escaping @MainActor () -> Void) throws -> Lease {
        // Deliberate recording/playback may retire a feed's background lease.
        // Cleanup stays in the existing transition and precedes configuration
        // by the successor, even when the feed had never activated audio.
        if !interruptible, case let .localAudio(previous, true, stop) = holder {
            releaseLocalAudio(previous)
            stop()
        }
        if let holder {
            switch holder {
            case .call: throw LocalAudioError.callInProgress
            case .localAudio: throw LocalAudioError.recordingInProgress
            }
        }
        let lease = Lease(id: UUID(), kind: .localAudio)
        holder = .localAudio(lease, interruptible: interruptible, interrupt: interrupt)
        generation = Generation()
        return lease
    }

    func acquire(_ kind: Kind) throws -> Lease {
        guard kind != .localAudio else { throw LocalAudioError.recordingInProgress }
        if case .call = holder { throw AdmissionError.busy }
        let previous = holder
        let lease = Lease(id: UUID(), kind: kind)
        holder = .call(lease)
        generation = Generation()
        if case let .localAudio(old, _, interrupt) = previous {
            releaseLocalAudio(old, deactivateSession: false)
            interrupt()
        }
        guard owner == lease else { throw CancellationError() }
        return lease
    }

    // The operation Task is deliberately never cancelled by its waiter. Both
    // native completion and any already-requested cleanup precede the handoff.
    func activateLocalAudio(for lease: Lease,
                            activate: @escaping @MainActor () async throws -> Void,
                            deactivate: @escaping @MainActor () async throws -> Void,
                            cleanupFailed: @escaping @MainActor () -> Void) async throws {
        try await waitForAudioHandoff(for: lease)
        guard lease.kind == .localAudio, localSession == nil else { throw CancellationError() }
        let session = LocalSession(lease: lease, deactivate: deactivate, cleanupFailed: cleanupFailed)
        localSession = session
        let id = UUID()
        let work = Task<Void, Error> { @MainActor [self] in
            defer { if transition?.id == id { transition = nil } }
            do { try await activate() }
            catch {
                // Configuration/activation may have partially succeeded. A Call
                // handoff retains its deliberate no-deactivation semantics.
                if session.state == .active { session.state = .deactivateRequested }
                await finishLocalSession(session)
                throw error
            }
            await finishLocalSession(session)
        }
        transition = (id, work)
        try await work.value
        try Task.checkCancellation()
        guard owner == lease, localSession === session, session.state == .active else { throw CancellationError() }
    }

    // SDK category/activation changes are synchronous after the existing
    // handoff drain, with no suspension across another owner's configuration.
    func reconfigureLocalAudio(for lease: Lease, configure: @MainActor () throws -> Void) async throws {
        try await waitForAudioHandoff(for: lease)
        guard owner == lease, localSession?.lease == lease, localSession?.state == .active else { throw CancellationError() }
        try configure()
    }

    func releaseLocalAudio(_ lease: Lease, deactivateSession: Bool = true) {
        if let session = localSession, session.lease == lease {
            // A stale local release cannot introduce a new disable after a Call
            // reserved the slot. A disable already in flight must still finish.
            if deactivateSession && owner == lease { session.state = .deactivateRequested }
            else if session.state == .active { session.state = .handoff }
            scheduleLocalCleanup(session)
        }
        releaseHolder(lease)
    }

    private func finishLocalSession(_ session: LocalSession) async {
        guard localSession === session else { return }
        switch session.state {
        case .active: return
        case .handoff:
            // An external interruption with no successor needs no disable;
            // a reserved Call retains cleanup until configuration succeeds.
            if owner?.kind != .phone && owner?.kind != .webRTC { localSession = nil }
            return
        case .deactivateRequested: break
        }
        do { try await session.deactivate() }
        catch { session.cleanupFailed() }
        if localSession === session { localSession = nil }
    }

    private func scheduleLocalCleanup(_ session: LocalSession) {
        guard transition == nil, session.state != .active else { return }
        let id = UUID()
        let work = Task<Void, Error> { @MainActor [self] in
            defer { if transition?.id == id { transition = nil } }
            await finishLocalSession(session)
        }
        transition = (id, work)
    }

    // Only a successful, synchronous Call configuration consumes the handoff.
    // Until then End/reset/cancellation still owes the local native cleanup.
    func audioHandoffConfigured(for lease: Lease) {
        guard owner == lease, lease.kind != .localAudio, transition == nil,
              localSession?.state == .handoff else { return }
        localSession = nil
    }

    func waitForAudioHandoff(for lease: Lease) async throws {
        while true {
            try Task.checkCancellation()
            guard owner == lease else { throw CancellationError() }
            guard let pending = transition else { return }
            // The previous local caller receives its activation error; cleanup
            // reports to its origin. Physical completion, including failure,
            // is required before the current owner may configure the session.
            _ = await pending.work.result
        }
    }


    func release(_ lease: Lease) {
        if lease.kind == .localAudio { releaseLocalAudio(lease); return }
        releaseHolder(lease)
    }

    private func releaseHolder(_ lease: Lease) {
        guard owner == lease else { return }
        // A Call cancelled before taking over native audio leaves the pending
        // local activation responsible for cleanup, even if another Call queues.
        if lease.kind != .localAudio, let session = localSession, session.state == .handoff {
            session.state = .deactivateRequested
            scheduleLocalCleanup(session)
        }
        holder = nil
        generation = Generation()
    }
}
