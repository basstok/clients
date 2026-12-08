import AVFoundation
import Combine
import ReplayKit
import Synchronization
import UIKit
@preconcurrency import WebRTC



// Keep the captured endpoint check on the main actor through bounded transport.
@MainActor private final class CallRequestFence {
    private let check: @MainActor () throws -> Void
    init(_ check: @escaping @MainActor () throws -> Void) { self.check = check }
    func requireCurrent() throws { try Task.checkCancellation(); try check() }
}

// A fixed authenticated source, independent of the Account currently on screen.
// The ordinary saved-session client never borrows AppState's replacement bearer.
@MainActor
final class CallSession {
    let connection: AccountConnection
    let member: MemberIdentity
    let authorizationID: UUID
    private let token: String
    private let api: BasstokAPI
    private let vault: SessionVault
    private let pushRegistration: (account: PushAccount, store: PushAccountStore)?
    private(set) var revoked = false
    private weak var runtime: CallRuntime?
    private var revocationCleanup: Task<Void, Never>?
    private let purgeRecordings: @MainActor (CallSession) async -> Void
    let discardCaptured: @MainActor (CallSession, URL) async -> Bool
    private let stageRecording: @MainActor (CallSession, CallRecordingTarget, URL, String) async throws -> PendingMutation
    private let retryRecording: @MainActor (CallSession, PendingMutation) async throws -> Asset

    var scopeKey: String { "\(connection.baseURL.absoluteString)|\(connection.accountID)" }

    init(connection: AccountConnection, member: MemberIdentity, token: String, authorizationID: UUID,
         api: BasstokAPI, vault: SessionVault,
         pushRegistration: (account: PushAccount, store: PushAccountStore)? = nil,
         stage: @escaping @MainActor (CallSession, CallRecordingTarget, URL, String) async throws -> PendingMutation,
         retry: @escaping @MainActor (CallSession, PendingMutation) async throws -> Asset,
         purge: @escaping @MainActor (CallSession) async -> Void,
         discard: @escaping @MainActor (CallSession, URL) async -> Bool) {
        self.connection = connection; self.member = member; self.token = token
        self.authorizationID = authorizationID; self.api = api; self.vault = vault
        self.pushRegistration = pushRegistration
        stageRecording = stage; retryRecording = retry; purgeRecordings = purge; discardCaptured = discard
    }

    func bind(to runtime: CallRuntime) {
        precondition(self.runtime == nil || self.runtime === runtime)
        self.runtime = runtime
    }

    func matches(connection: AccountConnection?, token: String?) -> Bool {
        connection?.baseURL == self.connection.baseURL && connection?.accountID == self.connection.accountID && token == self.token
    }

    func matches(_ account: PushAccount) -> Bool {
        account.purpose == .native_call && account.origin == connection.baseURL &&
            account.accountID == member.accountID && account.memberID == member.memberID && account.matches(token: token)
    }

    func revoke() {
        guard !revoked else { return }
        revoked = true
        revocationCleanup = Task { await purgeRecordings(self) }
        runtime?.beginEnding(using: self)
    }

    func finishRevocationCleanup() async { await revocationCleanup?.value }

    func requireCurrent() async throws {
        try Task.checkCancellation()
        guard !revoked else { throw CancellationError() }
        // Retain the exact saved binding.
        guard retainsPushRegistration else { revoke(); throw CancellationError() }
        let stored: String?
        do { stored = try await vault.token(for: connection) }
        catch { revoke(); throw error }
        guard stored == token, !revoked, retainsPushRegistration else {
            revoke()
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private var retainsPushRegistration: Bool {
        guard let binding = pushRegistration else { return true }
        return binding.store.purpose == .native_call && binding.account.purpose == .native_call &&
            binding.account.origin == connection.baseURL && binding.account.accountID == member.accountID &&
            binding.account.memberID == member.memberID && binding.store.accounts.contains(binding.account) &&
            binding.account.matches(token: token)
    }

    func validateNativePushRegistration(_ account: PushAccount) async throws {
        guard pushRegistration?.account == account,
              try await perform({ try await $0.hasNativeCallPushRegistration(account.registrationID) })
        else { throw CancellationError() }
    }

    func perform<Result: Sendable>(_ operation: @MainActor (BasstokAPI) async throws -> Result) async throws -> Result {
        try await requireCurrent()
        do {
            let result = try await operation(api)
            try await requireCurrent()
            return result
        } catch {
            if (error as? BasstokAPIError)?.isSessionExpired == true {
                revoke()
                _ = try? await vault.removeToken(ifMatching: token, for: connection)
            }
            throw error
        }
    }

    func validate() async throws { try await perform { try await $0.validateSavedAccount(memberID: member.memberID) } }
    private func qualified(_ call: BasstokCall, id: String, ownerAccountID: String) throws -> BasstokCall {
        guard call.id == id, call.ownerAccountID == ownerAccountID,
              call.startedBy.accountID == ownerAccountID,
              Set(call.participants.map(\.member)).count == call.participants.count,
              call.participants.contains(where: { $0.member == member }),
              call.participants.contains(where: { $0.member == call.startedBy }) else {
            throw BasstokTransportError.invalidResponse
        }
        // Member.joined neither owns an endpoint nor
        // identifies one incarnation of it. Cold history has no live generation.
        guard call.participants.allSatisfy({ participant in
            (!participant.joined || participant.endpointID != nil) &&
                participant.endpointID.map(CallParticipant.validEndpointID) != false
        }), let local = call.participants.first(where: { $0.member == member }),
              (call.endpointState == .unjoined) == !local.joined,
              call.status.isActive || (call.endpointState == .unjoined && call.participants.allSatisfy { !$0.joined }),
              call.endpointState == .thisSession || call.signals.isEmpty,
              call.signals.allSatisfy({ CallParticipant.validEndpointID($0.fromEndpointID) && CallParticipant.validEndpointID($0.toEndpointID) })
        else { throw BasstokTransportError.invalidResponse }
        return call
    }

    func validate(_ invitation: CallInvitation, media: CallMedia) throws {
        guard invitation.isValid(for: media), invitation.participants.contains(member), member.accountID == connection.accountID,
              Set(invitation.participants).count == invitation.participants.count,
              invitation.participants.allSatisfy({ $0.accountID == member.accountID }) || invitation.participants.count == 2 else {
            throw BasstokTransportError.invalidResponse
        }
    }

    func startCall(invitation: CallInvitation, media: CallMedia, outboundKbps: UInt32) async throws -> BasstokCall {
        try validate(invitation, media: media)
        let call = try await perform { try await $0.startCall(invitation: invitation, media: media, outboundKbps: outboundKbps) }
        let checked = try qualified(call, id: invitation.id, ownerAccountID: member.accountID)
        guard checked.startedBy == member, checked.media == media,
              Set(checked.participants.map(\.member)) == Set(invitation.participants),
              !checked.status.isActive || (checked.endpointState == .thisSession && checked.participants.contains(where: {
                  $0.member == member && $0.joined && $0.outboundKbps == outboundKbps
              })) else { throw BasstokTransportError.invalidResponse }
        return checked
    }
    func call(_ target: CallLocator) async throws -> BasstokCall {
        guard target.isValid else { throw BasstokTransportError.invalidResponse }
        let result = try await perform { try await $0.call(id: target.callID, ownerAccountID: target.ownerAccountID) }
        return try qualified(result, id: target.callID, ownerAccountID: target.ownerAccountID)
    }
    func callIce(_ target: CallLocator, endpointID: String) async throws -> CallIceConfiguration {
        try await perform { try await $0.callIce(target, endpointID: endpointID) }
    }
    func observeCallMedia(_ target: CallLocator, endpointID: String, peerID: String) async throws {
        try await perform { try await $0.observeCallMedia(target, endpointID: endpointID, peerID: peerID) }
    }
    func recordings(for call: BasstokCall) async throws -> [CallRecordingItem] {
        let checked = try qualified(call, id: call.id, ownerAccountID: call.ownerAccountID)
        let page = try await perform { try await $0.callRecordings(checked.locator) }
        let participants = Set(checked.participants.map(\.member))
        let mediaType = checked.media == .video ? "video/mp4" : "audio/mp4"
        guard page.items.count <= (checked.media == .video ? 4 : 8), page.items.allSatisfy({ item in
            participants.contains(item.participant) && ActivityPush.validReference(item.asset.id) &&
                !item.asset.name.isEmpty && item.asset.name.utf8.count <= 1024 &&
                item.asset.mediaType == mediaType && item.asset.size > 0 &&
                item.asset.size <= 64 * 1024 * 1024 * 1024 && item.asset.memberImage == nil &&
                PrivatePhoneLine.connection(item.asset.sha256)
        }) else { throw BasstokTransportError.invalidResponse }
        return page.items
    }
    func joinCall(_ target: CallLocator, expectedEndpointID: String?, outboundKbps: UInt32) async throws -> BasstokCall {
        let result = try await perform { try await $0.joinCall(id: target.callID, ownerAccountID: target.ownerAccountID, expectedEndpointID: expectedEndpointID, outboundKbps: outboundKbps) }
        let checked = try qualified(result, id: target.callID, ownerAccountID: target.ownerAccountID)
        guard !checked.status.isActive || (checked.endpointState == .thisSession && checked.participants.contains(where: {
            $0.member == member && $0.joined && $0.outboundKbps == outboundKbps
        })) else { throw BasstokTransportError.invalidResponse }
        return checked
    }
    func leaveCall(_ target: CallLocator, endpoint: CallEndpointDeparture) async {
        _ = try? await perform { try await $0.leaveCall(id: target.callID, ownerAccountID: target.ownerAccountID, endpoint: endpoint) }
    }
    func sendCallSignal(_ target: CallLocator, mutation: CallSignalMutation) async throws -> BasstokCall {
        let result = try await perform { try await $0.sendCallSignal(callID: target.callID, ownerAccountID: target.ownerAccountID, mutation: mutation) }
        return try qualified(result, id: target.callID, ownerAccountID: target.ownerAccountID)
    }
    private enum RetryCallRequest: Sendable {
        case read(CallLocator)
        case signal(CallLocator, CallSignalMutation)

        var target: CallLocator {
            switch self {
            case .read(let target), .signal(let target, _): target
            }
        }
    }
    private func callRequestAttempt(_ request: RetryCallRequest, fence: CallRequestFence) async throws -> BasstokCall {
        let target = request.target
        let result = try await perform { api in
            try fence.requireCurrent()
            switch request {
            case .read:
                return try await api.call(id: target.callID, ownerAccountID: target.ownerAccountID)
            case .signal(_, let mutation):
                return try await api.sendCallSignal(callID: target.callID, ownerAccountID: target.ownerAccountID, mutation: mutation)
            }
        }
        try fence.requireCurrent()
        return try qualified(result, id: target.callID, ownerAccountID: target.ownerAccountID)
    }
    // Both operations retain the captured Call and
    // endpoint; a signal also retains its immutable identity and payload.
    func sendCallSignalWithRetry(_ target: CallLocator, mutation: CallSignalMutation,
                                 requireEndpoint: @escaping @MainActor () throws -> Void) async throws -> BasstokCall {
        try await retryCallRequest(.signal(target, mutation), requireEndpoint: requireEndpoint)
    }
    func callWithRetry(_ target: CallLocator,
                       requireEndpoint: @escaping @MainActor () throws -> Void) async throws -> BasstokCall {
        guard target.isValid else { throw BasstokTransportError.invalidResponse }
        return try await retryCallRequest(.read(target), requireEndpoint: requireEndpoint)
    }
    private func retryCallRequest(_ request: RetryCallRequest,
                                  requireEndpoint: @escaping @MainActor () throws -> Void) async throws -> BasstokCall {
        let fence = CallRequestFence(requireEndpoint)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        for attempt in 0..<3 {
            try fence.requireCurrent()
            try await requireCurrent()
            try fence.requireCurrent()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw URLError(.timedOut) }
            do {
                let result = try await withThrowingTaskGroup(of: BasstokCall.self) { group in
                    group.addTask {
                        try await self.callRequestAttempt(request, fence: fence)
                    }
                    group.addTask {
                        try await Task.sleep(for: remaining)
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    guard let result = try await group.next() else { throw CancellationError() }
                    return result
                }
                try Task.checkCancellation()
                try fence.requireCurrent()
                return result
            } catch {
                guard let failure = error as? BasstokAPIError, failure.status == 409,
                      failure.code == "call_update_in_progress", failure.retryable, attempt < 2,
                      failure.retryAfter.map({ $0.isFinite && $0 > 0 && $0 <= 1 }) ?? true else { throw error }
                // Bounded jitter keeps a burst from competing again at once.
                let delay = Duration.milliseconds(Int64.random(in: 1000...1250))
                guard ContinuousClock.now.advanced(by: delay) < deadline else { throw error }
                try fence.requireCurrent()
                try await requireCurrent()
                try fence.requireCurrent()
                try await Task.sleep(for: delay)
            }
        }
        throw CancellationError() // The final attempt always returns or throws above.
    }
    func setCallRecordingConsent(_ target: CallLocator, endpointID: String, accepted: Bool) async throws -> BasstokCall {
        let result = try await perform { try await $0.setCallRecordingConsent(id: target.callID, ownerAccountID: target.ownerAccountID, endpointID: endpointID, accepted: accepted) }
        return try qualified(result, id: target.callID, ownerAccountID: target.ownerAccountID)
    }
    func memberForegroundEvents() async throws -> AsyncThrowingStream<ForegroundSignal, Error> {
        try await perform { try await $0.foregroundEvents(scope: .member(member.memberID), cursor: nil) }
    }
    func uploadRecording(_ recording: PendingCallRecording) async throws -> Asset {
        try await perform { try await $0.uploadCallRecording(recording, admitted: { [self] in try await requireCurrent() }) }
    }
    func stageCallRecording(target: CallRecordingTarget, fileURL: URL, assetID: String) async throws -> PendingMutation {
        try await requireCurrent()
        return try await stageRecording(self, target, fileURL, assetID)
    }
    func retryCallRecording(_ mutation: PendingMutation) async throws -> Asset {
        try await requireCurrent()
        return try await retryRecording(self, mutation)
    }
}

@MainActor
final class CallRuntime: NSObject, ObservableObject {
    private let system: SystemPhone?
    private var mayLeaveEndpoint = true

    private func traceLifecycle(_ phase: String, error: Error? = nil) {
    }


    init(system: SystemPhone? = nil) {
        self.system = system
        super.init()
    }

    var ownsSystemMediaLease: Bool {
        mediaLease.map { MediaOwnership.shared.owner == $0 } ?? false
    }

    func isCurrentSystemCall(_ state: CallSession, openingID: UUID) -> Bool {
        self.openingID == openingID && matchesSource(state) && !isEnding && mayLeaveEndpoint
    }

    func startFromSystem(_ state: CallSession, openingID: UUID) {
        guard isCurrentSystemCall(state, openingID: openingID), openingTask == nil,
              let launch, case .start = launch else { return }
        openingTask = Task { [weak self] in
            guard let self else { return }
            await begin(launch: launch, using: state)
            openingTask = nil
        }
    }

    func answerFromSystem(_ state: CallSession, openingID: UUID) {
        guard isCurrentSystemCall(state, openingID: openingID), openingTask == nil,
              call?.endpointState == .unjoined else { return }
        openingTask = Task { [weak self] in
            guard let self else { return }
            await answer(using: state)
            openingTask = nil
        }
    }

    func endFromSystem(_ state: CallSession, openingID: UUID) {
        guard source === state, self.openingID == openingID else { return }
        presented = false
        beginEnding(using: state)
    }

    func systemCallFailed(_ state: CallSession, openingID: UUID) {
        guard isCurrentSystemCall(state, openingID: openingID) else { return }
        status = localized("The system call could not start.")
        beginEnding(using: state)
    }

    func systemAudioDeactivated(openingID: UUID) {
        guard self.openingID == openingID, isEnding || leaving else { return }
        Task { [weak self] in
            guard let self, self.openingID == openingID else { return }
            await stopLocalMedia()
        }
    }

    func setMutedFromSystem(_ muted: Bool, source state: CallSession, openingID: UUID) -> Bool {
        guard isCurrentSystemCall(state, openingID: openingID), ownsJoinedEndpoint,
              ownsSystemMediaLease, let localAudio else { return false }
        microphoneEnabled = !muted
        localAudio.isEnabled = !muted
        return true
    }
    @Published private(set) var call: BasstokCall?
    @Published private(set) var status = localized("Calling…")
    @Published private(set) var localVideo: RTCVideoTrack?
    @Published private(set) var remoteVideos: [MemberIdentity: RTCVideoTrack] = [:]
    @Published private(set) var microphoneEnabled = true
    @Published private(set) var cameraEnabled = false
    @Published private(set) var savingRecording = false
    @Published private(set) var recordingCleanupFailed = false

    private static let initializeSSL: Void = {
        RTCInitializeSSL()
    }()
    private var factory: RTCPeerConnectionFactory?
    private var mediaLease: MediaOwnership.Lease?
    private var mediaPreparation: Task<Void, Error>?
    private var mediaStopping: Task<Bool, Never>?
    private var recordingStartTask: Task<Void, Error>?
    private var recordingStopTask: Task<Void, Never>?
    private let constraints = RTCMediaConstraints(
        mandatoryConstraints: nil, optionalConstraints: nil
    )
    // The existing peer owns its exact two live endpoint generations. A Member
    // can rejoin without an intervening unjoined snapshot reaching this device.
    private struct Peer {
        let localEndpointID: String
        let remoteEndpointID: String
        let connection: RTCPeerConnection
        let delegate: CallPeerDelegate?
        var pendingCandidates: [RTCIceCandidate] = []
        var pendingLocalCandidates: [RTCIceCandidate] = []
        var descriptionSent = false
        var sentOffer = false
        var nextRecovery: ContinuousClock.Instant?
        var disconnectedAt: ContinuousClock.Instant?
        var nextMediaReport: ContinuousClock.Instant?
    }
    private var peers: [MemberIdentity: Peer] = [:]
    private var localEndpointID: String?
    private var iceEndpointID: String?
    private var relayIceServers: [RTCIceServer] = []
    private var relayExpiresAt: ContinuousClock.Instant?
    private var lastIceCheck: ContinuousClock.Instant?
    private var nextIceCheck: ContinuousClock.Instant?
    private var iceRefreshTask: Task<Void, Never>?
    private var mediaObservationTask: Task<Void, Never>?

    var ownsJoinedEndpoint: Bool {
        guard mayLeaveEndpoint, let call, call.endpointState == .thisSession,
              let localEndpointID else { return false }
        return call.participants.contains { $0.member == currentMember && $0.joined && $0.endpointID == localEndpointID }
    }

    private func currentPeer(_ member: MemberIdentity, connection: RTCPeerConnection) -> Peer? {
        guard ownsJoinedEndpoint, let peer = peers[member], peer.connection === connection,
              peer.localEndpointID == localEndpointID,
              call?.participants.contains(where: {
                  $0.member == member && $0.joined && $0.endpointID == peer.remoteEndpointID
              }) == true else { return nil }
        return peer
    }
    private var processedSignals: Set<String> = []
    private var localAudio: RTCAudioTrack?
    private var cameraCapturer: RTCCameraVideoCapturer?
    private var eventTask: Task<Void, Never>?
    private var invitationExpiry: Task<Void, Never>?
    private var invitationExpiryValue: String?
    private var recordingLimitTask: Task<Void, Never>?
    private var recorder: CallEndpointRecorder?
    private enum PendingRecording {
        case captured(CallRecordingTarget, URL, String)
        case staged(PendingMutation)

        var id: String {
            switch self {
            case let .captured(_, _, id): id
            case let .staged(mutation): mutation.id
            }
        }
    }
    private var pendingRecording: PendingRecording?
    private var leaving = false
    private var isEnding: Bool { leaving || endingTask != nil }

    // The typed launch describes intent before permission/admission completes;
    // it never claims that media is connected or a camera is available.
    var presentationMedia: CallMedia? { call?.media ?? launch?.media }
    var title: String { presentationMedia == .video ? localized("Video Call") : localized("Audio Call") }
    var incomingCaller: CallParticipant? {
        call?.participants.first { $0.member == call?.startedBy }
    }
    var isIncoming: Bool {
        guard let call, let currentMember else { return false }
        return call.endpointState == .unjoined && call.participants.first(where: { $0.member == currentMember })?.joined == false
    }
    var isConnected: Bool { currentConnectionPresentation == .connected }
    private var recordingCaptureAvailable: Bool {
        return RPScreenRecorder.shared().isAvailable
    }
    var canRecord: Bool { presented && recordingPresentationID != nil && recordingCaptureAvailable &&
        call?.status.isActive == true && ownsJoinedEndpoint && system?.audio.active == true &&
        !isIncoming && !isEnding && recordingDeparture == nil && recorder == nil && !recordingCleanupFailed }
    var hasPendingRecording: Bool {
        pendingRecording != nil
    }
    var hasConsented: Bool {
        guard let call, let currentMember else { return false }
        return call.recordingConsentedMembers.contains(currentMember)
    }
    var remoteParticipants: [CallParticipant] {
        guard let currentMember else { return [] }
        return call?.participants.filter { $0.member != currentMember } ?? []
    }

    // Disposable presentation derived from current native peers, never another
    // admission/readiness owner. Engine joined/live does not prove ICE+DTLS.
    enum ConnectionPresentation: CaseIterable, Equatable {
        case calling, connecting, connected, reconnecting, failed

        var text: String {
            switch self {
            case .calling: localized("Calling…")
            case .connecting: localized("Connecting…")
            case .connected: localized("Connected")
            case .reconnecting: localized("Reconnecting…")
            case .failed: localized("A participant could not connect.")
            }
        }

        func replacing(_ current: String, force: Bool = false) -> String {
            // Ordinary peer transitions must not overwrite recording/results or
            // unrelated errors. Explicit apply/failure retains its prior role.
            force || Self.allCases.contains(where: { $0.text == current }) ? text : current
        }
    }

    static func connectionPresentation(for states: [RTCPeerConnectionState?]) -> ConnectionPresentation {
        guard !states.isEmpty else { return .calling }
        if states.contains(where: { $0 == .failed || $0 == .closed }) { return .failed }
        if states.contains(.disconnected) { return .reconnecting }
        return states.allSatisfy { $0 == .connected } ? .connected : .connecting
    }

    private var currentConnectionPresentation: ConnectionPresentation? {
        guard let state = source, matchesSource(state), !isEnding,
              let call, call.status.isActive, ownsJoinedEndpoint, let currentMember,
              call.participants.contains(where: { $0.member == currentMember && $0.joined }) else { return nil }
        let states = call.participants.filter { $0.joined && $0.member != currentMember }
            .map { participant in
                guard let peer = peers[participant.member], peer.remoteEndpointID == participant.endpointID else { return nil as RTCPeerConnectionState? }
                return peer.connection.connectionState
            }
        return Self.connectionPresentation(for: states)
    }

    private func refreshConnectionPresentation(force: Bool = false) {
        guard let next = currentConnectionPresentation else { return }
        status = next.replacing(status, force: force)
        if next == .connected { system?.nativeConnected(self, openingID: openingID) }
    }

    private var currentMember: MemberIdentity?
    private var outboundKbps: UInt32 = 128

    private func matchesSource(_ state: CallSession) -> Bool {
        source === state && !state.revoked && currentMember == state.member
    }

    private func requireSource(_ state: CallSession) throws {
        try Task.checkCancellation()
        guard !isEnding, matchesSource(state) else { throw CancellationError() }
    }

    func avatarMemberID(for member: MemberIdentity, using state: AppState) -> String? {
        // An avatar fetch through visible AppState may use only that same source.
        source.map { state.isSelectedCallSource($0) } == true &&
            member.accountID == currentMember?.accountID ? member.memberID : nil
    }

    var localMember: MemberIdentity? { currentMember }
    @Published var presented = false {
        willSet {
            traceLifecycle(newValue ? "presentation-open" : "presentation-close")
            if !newValue { closeRecordingPresentation() }
        }
    }
    private var recordingPresentationID: UUID?
    private var recordingDeparture: Task<Void, Never>?

    func recordingScreenAppeared() {
        guard presented, source?.revoked == false, recordingPresentationID == nil else { return }
        recordingPresentationID = UUID()
    }

    func closeRecordingPresentation() {
        recordingPresentationID = nil
        recorder?.admission.close() // before navigation, scene departure or cleanup suspension
        recordingStartTask?.cancel()
        guard recordingDeparture == nil, let source, let call,
              recorder != nil || call.recordingStatus == .recording || call.recordingStatus == .awaitingConsent else { return }
        let consentEndpointID = localEndpointID
        recordingDeparture = Task { [weak self] in
            guard let self else { return }
            let stopping = Task { await finishRecording(using: source) }
            if !source.revoked, ownsJoinedEndpoint, let consentEndpointID {
                let stopped = try? await source.setCallRecordingConsent(call.locator, endpointID: consentEndpointID, accepted: false)
                if let stopped, self.source === source, self.call?.locator == call.locator, !isEnding {
                    try? await apply(stopped, using: source)
                }
            }
            await stopping.value
            if self.source === source, !source.revoked, self.call?.locator == call.locator, !isEnding {
                status = recordingCleanupFailed ? localized("Couldn’t finish closing the recording. Try again.") :
                    localized("Recording is off on this device. Your call continues.")
            }
            recordingDeparture = nil
        }
    }
    @Published private(set) var openingID = UUID()
    private var openingTask: Task<Void, Never>?
    private var endingTask: Task<Void, Never>?
    private var launch: CallLaunch?
    @Published private(set) var canRetryStart = false

    var occupied: Bool { launch != nil || openingTask != nil || endingTask != nil || recordingDeparture != nil ||
        mediaStopping != nil || mediaLease != nil || pendingRecording != nil || savingRecording }

    // SystemPhone retains the already
    // reported provider/UUID; adoption does not report or acquire media again.
    func adoptIncomingWake(_ incoming: BasstokCall, using state: CallSession) throws {
        guard !occupied, !state.revoked, incoming.status.isActive, incoming.endpointState == .unjoined,
              incoming.participants.contains(where: { $0.member == state.member && !$0.joined && $0.endpointID == nil })
        else { throw CancellationError() }
        source = state; currentMember = state.member; state.bind(to: self)
        launch = .answer(incoming); call = incoming
        canRetryStart = false; leaving = false; mayLeaveEndpoint = true; localEndpointID = nil
        processedSignals.removeAll()
        invitationExpiry?.cancel(); invitationExpiry = nil; invitationExpiryValue = nil
        openingID = UUID()
        status = localized("{0} is calling.", callerName(in: incoming))
        presented = true
    }

    func observeIncomingWake(using state: CallSession) { observeUpdates(using: state) }

    func open(_ launch: CallLaunch, using state: CallSession) async throws {
        guard !occupied, endingTask == nil else { throw MediaOwnership.AdmissionError.busy }
        if case let .start(invitation, media) = launch { try state.validate(invitation, media: media) }
        guard let system else { throw MediaOwnership.AdmissionError.busy }
        source = state
        currentMember = state.member
        state.bind(to: self)
        self.launch = launch
        canRetryStart = false
        call = nil
        processedSignals.removeAll()
        leaving = false
        mayLeaveEndpoint = true
        localEndpointID = nil
        invitationExpiry?.cancel(); invitationExpiry = nil; invitationExpiryValue = nil
        openingID = UUID()
        status = localized("Calling…")
        presented = true
        if case let .start(_, media) = launch {
            do { try system.beginNative(self, source: state, openingID: openingID, incoming: nil, media: media) }
            catch { self.launch = nil; source = nil; currentMember = nil; presented = false; throw error }
            return
        }
        openingTask = Task { [weak self] in
            guard let self else { return }
            await begin(launch: launch, using: state)
            openingTask = nil
        }
        await openingTask?.value
    }

    func beginEnding(using state: CallSession) {
        guard source === state, endingTask == nil else { return }
        traceLifecycle("runtime-begin-ending")
        // Close local admission immediately, before waiting for any transport.
        canRetryStart = false
        system?.endNative(self, openingID: openingID)
        closeRecordingPresentation()
        openingTask?.cancel()
        eventTask?.cancel(); invitationExpiry?.cancel(); recordingLimitTask?.cancel()
        localAudio?.isEnabled = false; localVideo?.isEnabled = false
        closePeers()
        let endingCall = call
        if state.revoked { call = nil; presented = false }
        endingTask = Task { [weak self] in
            guard let self else { return }
            await leave(using: state, snapshot: endingCall)
            await state.finishRevocationCleanup()
            endingTask = nil
        }
    }

    func retryStart() {
        guard canRetryStart, let source, !source.revoked, let launch,
              openingTask == nil, endingTask == nil, !leaving, let system,
              case let .start(_, media) = launch else { return }
        canRetryStart = false
        status = localized("Calling…")
        do { try system.beginNative(self, source: source, openingID: openingID, incoming: nil, media: media) }
        catch { status = error.localizedDescription; canRetryStart = true }
    }

    func finishEnding() async { await endingTask?.value }

    func end() {
        if let identity = system?.controlIdentity(for: self) { system?.requestEnd(for: identity) }
        else if let source { beginEnding(using: source) }
    }
    func answer() async { system?.requestAnswer(for: system?.controlIdentity(for: self)) }
    func requestRecording() async { if let source { await requestRecording(using: source) } }
    func respondToRecording(_ accepted: Bool) async { if let source { await respondToRecording(accepted, using: source) } }
    func retryPendingRecording() async { if let source { await retryPendingRecording(using: source) } }

    func revoke(connection: AccountConnection?, token: String?) {
        guard source?.matches(connection: connection, token: token) == true else { return }
        source?.revoke()
    }

    func credentialsChanged(connection: AccountConnection?, token: String?) {
        guard let source, let connection, source.connection.baseURL == connection.baseURL,
              source.connection.accountID == connection.accountID,
              !source.matches(connection: connection, token: token) else { return }
        source.revoke()
    }

    func begin(launch: CallLaunch, using state: CallSession) async {
        guard source === state, !leaving, !state.revoked, call == nil,
              mediaPreparation == nil, mediaStopping == nil else { return }
        guard currentMember != nil else {
            status = localized("Recover your account to make a call.")
            return
        }
        do {
            switch launch {
            case let .start(invitation, media):
                status = localized("Requesting {0} access…", media == .video ? "camera and microphone" : "microphone")
                try await prepareLocalMedia(media)
                try requireSource(state)
                outboundKbps = media == .video ? 1_600 : 128
                let started = try await state.startCall(
                    invitation: invitation, media: media, outboundKbps: outboundKbps
                )
                try requireSource(state)
                localEndpointID = started.participants.first { $0.member == state.member }?.endpointID
                call = started
                if started.status.isActive {
                    guard let system else { throw CancellationError() }
                    try system.nativeAdmitted(self, openingID: openingID)
                    try await system.waitForNativeAudio(self, openingID: openingID)
                    try requireSource(state)
                }
                try await apply(started, using: state)
            case let .answer(incoming):
                try requireSource(state)
                let current = try await state.call(incoming.locator)
                try requireSource(state)
                guard current.endpointState == .unjoined else {
                    closeUnownedEndpoint(current, using: state)
                    return
                }
                guard current.status.isActive, current.participants.contains(where: {
                    $0.member == currentMember && !$0.joined
                }) else { throw BasstokTransportError.invalidResponse }
                call = current
                status = localized("{0} is calling.", callerName(in: current))
                guard let system else { throw CancellationError() }
                try system.beginNative(self, source: state, openingID: openingID, incoming: current, media: current.media)
            }
            if call?.status.isActive == true { observeUpdates(using: state) }
        } catch {
            guard source === state else { return }
            traceLifecycle("runtime-begin-failed", error: error)
            status = error.localizedDescription
            closePeers()
            system?.endNative(self, openingID: openingID)
            await stopLocalMedia()
            if !leaving, endingTask == nil, !state.revoked, case .start = launch, call == nil {
                canRetryStart = true
            } else if !isEnding { beginEnding(using: state) }
        }
    }

    func answer(using state: CallSession) async {
        guard matchesSource(state), let call, call.endpointState == .unjoined,
              mediaPreparation == nil, mediaStopping == nil, !isEnding else { return }
        // Capture at Answer, before any await; rereading never retargets an old action.
        let predecessor = call.participants.first { $0.member == state.member }?.endpointID
        do {
            try requireSource(state)
            let current = try await state.call(call.locator)
            try requireSource(state)
            guard current.endpointState == .unjoined,
                  current.participants.first(where: { $0.member == state.member })?.endpointID == predecessor else {
                closeUnownedEndpoint(current, using: state)
                return
            }
            guard current.status.isActive else { try await apply(current, using: state); return }
            status = localized("Requesting {0} access…", call.media == .video ? "camera and microphone" : "microphone")
            try await prepareLocalMedia(call.media)
            try requireSource(state)
            outboundKbps = call.media == .video ? 1_600 : 128
            let joined = try await state.joinCall(call.locator, expectedEndpointID: predecessor, outboundKbps: outboundKbps)
            try requireSource(state)
            guard self.call?.locator == call.locator else { throw CancellationError() }
            localEndpointID = joined.participants.first { $0.member == state.member }?.endpointID
            self.call = joined
            if joined.status.isActive {
                guard let system else { throw CancellationError() }
                try system.nativeAdmitted(self, openingID: openingID)
                try await system.waitForNativeAudio(self, openingID: openingID)
                try requireSource(state)
            }
            try await apply(joined, using: state)
        } catch {
            guard source === state else { return }
            traceLifecycle("runtime-answer-failed", error: error)
            status = error.localizedDescription
            if localEndpointID == nil { mayLeaveEndpoint = false } // Failed/uncertain admission owns no replacement.
            closePeers()
            beginEnding(using: state)
        }
    }

    // A sibling session won the endpoint. Close only
    // local presentation/media; never decline, leave or withdraw its consent.
    private func closeUnownedEndpoint(_ next: BasstokCall, using state: CallSession) {
        guard source === state else { return }
        mayLeaveEndpoint = false
        call = next
        presented = false
        beginEnding(using: state)
    }

    func requestRecording(using state: CallSession) async {
        await respondToRecording(true, using: state)
    }

    func respondToRecording(_ accepted: Bool, using state: CallSession) async {
        guard let call, ownsJoinedEndpoint, let consentEndpointID = localEndpointID else { return }
        if !accepted { closeRecordingPresentation(); return }
        if !canRecord {
            status = localized("Recording is unavailable on this device.")
            return
        }
        let presentation = recordingPresentationID
        do {
            try requireSource(state)
            let next = try await state.setCallRecordingConsent(call.locator, endpointID: consentEndpointID, accepted: accepted)
            try requireSource(state)
            guard ownsJoinedEndpoint, next.endpointState == .thisSession,
                  next.participants.first(where: { $0.member == state.member })?.endpointID == consentEndpointID else {
                try await apply(next, using: state)
                return
            }
            if accepted, presentation != recordingPresentationID || !presented {
                _ = try? await state.setCallRecordingConsent(call.locator, endpointID: consentEndpointID, accepted: false)
                return
            }
            try requireSource(state)
            guard self.call?.locator == call.locator else { throw CancellationError() }
            try await apply(next, using: state)
        } catch {
            if source === state, self.call?.locator == call.locator { status = error.localizedDescription }
        }
    }

    func toggleMicrophone() {
        guard !isEnding, source?.revoked == false, call?.status.isActive == true,
              ownsJoinedEndpoint else { return }
        system?.requestMute(microphoneEnabled, for: system?.controlIdentity(for: self))
    }

    func toggleCamera() {
        guard !isEnding, source?.revoked == false, call?.status.isActive == true,
              ownsJoinedEndpoint else { return }
        cameraEnabled.toggle()
        localVideo?.isEnabled = cameraEnabled
    }

    private func leave(using state: CallSession, snapshot: BasstokCall? = nil) async {
        guard source === state, !leaving else { return }
        recorder?.admission.close()
        recordingPresentationID = nil
        leaving = true
        system?.endNative(self, openingID: openingID)
        canRetryStart = false
        eventTask?.cancel(); invitationExpiry?.cancel(); recordingLimitTask?.cancel()
        openingTask?.cancel()
        closePeers()
        let finalCall = snapshot ?? call
        if finalCall != nil { await finishRecording(using: state) }
        await stopLocalMedia()
        if let call = finalCall, matchesSource(state), mayLeaveEndpoint, call.status.isActive,
           call.endpointState != .otherSession {
            // Explicit captured generation, including a retired endpoint on an
            // unjoined re-invitation. Never borrow a newer snapshot's ownership.
            if let endpoint = localEndpointID ?? call.participants.first(where: { $0.member == state.member })?.endpointID {
                await state.leaveCall(call.locator, endpoint: .endpoint(endpoint))
            } else if call.endpointState == .unjoined {
                await state.leaveCall(call.locator, endpoint: .unjoined)
            }
        }
        // A lost start response supplies no captured endpoint generation. Its
        // server-owned invitation expires; cleanup never guesses or rejoins it.
        if state.revoked, case let .captured(_, file, _) = pendingRecording {
            if await state.discardCaptured(state, file) { pendingRecording = nil }
            else { recordingCleanupFailed = true; status = localized("The recording could not be removed.") }
        }
        if case .staged = pendingRecording { pendingRecording = nil } // existing outbox owns retry
        launch = nil
        call = nil
        traceLifecycle("runtime-leave-complete")
    }

    private func observeUpdates(using state: CallSession) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let self else { return }
            // Reconnect the existing event stream, never poll Call status.
            for attempt in 0..<3 {
                do {
                    try self.requireSource(state)
                    let events = try await state.memberForegroundEvents()
                    for try await event in events {
                        try self.requireSource(state)
                        try await state.requireCurrent()
                        if event.type == "authentication-expired" ||
                            (["access-revoked", "resource-unavailable"].contains(event.type) && event.chatID == nil) {
                            state.revoke()
                            return
                        }
                        if event.type == "call" || event.type == "ready" || event.type == "reset" {
                            await self.refresh(using: state)
                        }
                    }
                } catch is CancellationError { return }
                catch { }
                guard !Task.isCancelled, self.matchesSource(state), !self.isEnding else { return }
                if attempt < 2 {
                    do { try await Task.sleep(for: .seconds(2 << attempt)) } catch { return }
                }
            }
        }
        scheduleInvitationExpiry(using: state)
    }

    private func scheduleInvitationExpiry(using state: CallSession) {
        guard let call, call.status.isActive, call.endpointState == .unjoined || call.status == .ringing,
              let expiry = RecentPhoneCall.date(call.expiresAt) else {
            invitationExpiry?.cancel(); invitationExpiry = nil; invitationExpiryValue = nil
            return
        }
        if invitationExpiry != nil, invitationExpiryValue == call.expiresAt { return }
        invitationExpiry?.cancel()
        invitationExpiryValue = call.expiresAt
        let opening = openingID
        invitationExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) } catch { return }
            guard let self, self.openingID == opening, self.matchesSource(state), !self.isEnding else { return }
            // One expiry read catches a sibling answer even if SSE was lost.
            await self.refresh(using: state)
            guard self.openingID == opening, self.matchesSource(state), !self.isEnding,
                  let current = self.call, current.endpointState == .unjoined || current.status == .ringing,
                  current.expiresAt == call.expiresAt else { return }
            // The backend owns expiry. Do not turn an uncertain/expired ring
            // into a decline mutation against another session's endpoint.
            self.closeUnownedEndpoint(current, using: state)
        }
    }

    private func refresh(using state: CallSession) async {
        guard let call, !leaving else { return }
        let opening = openingID
        let endpoint = localEndpointID
        let participantEndpoint = call.participants.first { $0.member == state.member }?.endpointID
        let generations = Dictionary(uniqueKeysWithValues: call.participants.compactMap { participant -> (MemberIdentity, String)? in
            guard participant.joined, let generation = participant.endpointID else { return nil }
            return (participant.member, generation)
        })
        let requireCaptured: @MainActor () throws -> Void = {
            try self.requireSource(state)
            guard !self.leaving, self.openingID == opening, self.localEndpointID == endpoint,
                  let current = self.call, current.locator == call.locator, current.endpointState == call.endpointState,
                  current.participants.first(where: { $0.member == state.member })?.endpointID == participantEndpoint,
                  current.participants.filter(\.joined).count == generations.count,
                  current.participants.filter(\.joined).allSatisfy({ generations[$0.member] == $0.endpointID })
            else { throw CancellationError() }
        }
        let next: BasstokCall
        do {
            next = try await state.callWithRetry(call.locator, requireEndpoint: requireCaptured)
        }
        catch {
            guard (try? requireCaptured()) != nil else { return }
            if isTransientCallRead(error) {
                status = localized("Reconnecting…")
                return
            }
            traceLifecycle("runtime-refresh-failed", error: error)
            status = localized("Call unavailable.")
            mayLeaveEndpoint = false // A failed read does not prove endpoint ownership.
            await leave(using: state)
            return
        }
        guard (try? requireCaptured()) != nil else { return }
        do {
            try await apply(next, using: state)
        } catch {
            guard source === state, openingID == opening, localEndpointID == endpoint, !isEnding else { return }
            traceLifecycle("runtime-refresh-failed", error: error)
            status = localized("Call unavailable.")
            mayLeaveEndpoint = false
            await leave(using: state)
        }
    }

    private func isTransientCallRead(_ error: Error) -> Bool {
        if let failure = error as? BasstokAPIError {
            return (failure.status == 409 && failure.code == "call_update_in_progress" && failure.retryable) ||
                (ownsJoinedEndpoint && [429, 502, 503, 504].contains(failure.status))
        }
        guard ownsJoinedEndpoint, let failure = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet]
            .contains(failure.code)
    }

    private func apply(_ next: BasstokCall, using state: CallSession) async throws {
        try requireSource(state)
        guard let currentMember, next.participants.contains(where: { $0.member == currentMember }) else {
            throw BasstokTransportError.invalidResponse
        }
        if let call {
            guard next.locator == call.locator, next.startedBy == call.startedBy, next.media == call.media,
                  Set(next.participants.map(\.member)) == Set(call.participants.map(\.member)) else {
                throw BasstokTransportError.invalidResponse
            }
        }
        if next.status.isActive, next.endpointState == .thisSession, localEndpointID == nil {
            // SSE may beat our explicit Join response. Only that response can
            // capture the new generation; a read cannot adopt another opening.
            if openingTask != nil, mediaLease != nil { return }
            closeUnownedEndpoint(next, using: state)
            return
        }
        let previousRecording = call?.recordingStatus
        call = next
        if !next.status.isActive {
            status = localized(next.status == .interrupted ? "Call interrupted." : "Call ended.")
            mayLeaveEndpoint = false
            await leave(using: state)
            return
        }
        // Member.joined is not local ownership.
        if next.endpointState == .otherSession || (localEndpointID != nil &&
            (next.endpointState != .thisSession || next.participants.first(where: { $0.member == currentMember })?.endpointID != localEndpointID)) {
            closeUnownedEndpoint(next, using: state)
            return
        }
        scheduleInvitationExpiry(using: state)
        guard ownsJoinedEndpoint else {
            status = localized("{0} is calling.", callerName(in: next))
            return
        }

        let joined = next.participants.filter { $0.joined && $0.member != currentMember }
        // invalidate even if Member.joined stayed true.
        // Close before awaiting another operation; queued old callbacks then fail
        // the exact peer and captured generation checks.
        for (member, peer) in peers where !joined.contains(where: {
            $0.member == member && $0.endpointID == peer.remoteEndpointID
        }) {
            peers.removeValue(forKey: member)?.connection.close()
            remoteVideos.removeValue(forKey: member)
        }
        guard mediaLease != nil else { refreshConnectionPresentation(); return }
        if let endpoint = localEndpointID {
            let opening = openingID
            await refreshIce(using: state, target: next.locator, endpoint: endpoint, opening: opening)
            guard ownsJoinedEndpoint, localEndpointID == endpoint, openingID == opening, matchesSource(state), !isEnding else { return }
        }
        guard let latest = call else { return }
        scheduleMediaObservation(using: state)
        for participant in latest.participants where participant.joined && participant.member != currentMember {
            let peer = try peer(for: participant)
            if currentMember < participant.member { await offerPeer(to: participant.member, peer: peer, using: state) }
        }
        for signal in latest.signals.sorted(using: KeyPathComparator(\.sequence))
            where !processedSignals.contains(signal.id) {
            try requireSource(state)
            do { try await apply(signal, using: state) }
            catch {
                try requireSource(state)
                if call?.participants.contains(where: { $0.member == signal.from && $0.endpointID == signal.fromEndpointID }) == true {
                    throw error
                }
            }
            processedSignals.insert(signal.id)
        }
        applyBandwidthLimit()
        try requireSource(state)
        guard mediaLease != nil else { return }
        refreshConnectionPresentation(force: true)
        guard call == next else { return } // A newer apply owns recording transitions after suspension.

        guard ownsJoinedEndpoint, let consentEndpointID = localEndpointID else { return }
        if next.recordingStatus == .recording && previousRecording != .recording {
            guard canRecord, let presentation = recordingPresentationID else {
                _ = try? await state.setCallRecordingConsent(next.locator, endpointID: consentEndpointID, accepted: false)
                return
            }
            do {
                let endpointRecorder = try CallEndpointRecorder(target: CallRecordingTarget(call: next))
                recorder = endpointRecorder
                let starting = Task { try await endpointRecorder.start() }
                recordingStartTask = starting
                defer { recordingStartTask = nil }
                try await starting.value
                try requireSource(state)
                guard recordingPresentationID == presentation, presented else {
                    endpointRecorder.admission.close()
                    throw CancellationError()
                }
                status = localized("Recording")
                recordingLimitTask?.cancel()
                recordingLimitTask = Task { [weak self, weak state] in
                    try? await Task.sleep(for: .seconds(30 * 60))
                    guard !Task.isCancelled, let self, let state,
                          self.matchesSource(state), !self.leaving,
                          let active = self.call,
                          active.recordingStatus == .recording
                    else { return }
                    _ = try? await state.setCallRecordingConsent(
                        active.locator, endpointID: consentEndpointID, accepted: false
                    )
                }
            } catch {
                if matchesSource(state), !leaving {
                    _ = try? await state.setCallRecordingConsent(next.locator, endpointID: consentEndpointID, accepted: false)
                    if matchesSource(state), !leaving { status = localized("Recording could not start.") }
                }
            }
        } else if previousRecording == .recording && next.recordingStatus != .recording {
            await finishRecording(using: state)
        }
    }

    private func peerConfiguration() -> RTCConfiguration {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.continualGatheringPolicy = .gatherContinually
        configuration.iceServers = [RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478"])]
        if let expiry = relayExpiresAt, expiry > .now { configuration.iceServers += relayIceServers }
        return configuration
    }

    private func refreshIce(
        using state: CallSession, target: CallLocator, endpoint: String, opening: UUID, recovering: Bool = false
    ) async {
        guard ownsIceEndpoint(state, target: target, endpoint: endpoint, opening: opening) else { return }
        if iceEndpointID != endpoint {
            iceRefreshTask?.cancel()
            iceRefreshTask = nil
            iceEndpointID = endpoint
            relayIceServers.removeAll()
            relayExpiresAt = nil
            lastIceCheck = nil
            nextIceCheck = nil
        }
        let now = ContinuousClock.now
        if let next = nextIceCheck, next > now {
            if !recovering { return }
            if let lastIceCheck, lastIceCheck.advanced(by: .seconds(5)) > now { return }
            // Here the task is a scheduled future refresh, not an in-flight read.
            iceRefreshTask?.cancel()
            iceRefreshTask = nil
        }
        if let task = iceRefreshTask { await task.value; return }
        lastIceCheck = now
        let task = Task { [weak self] in
            let result = try? await state.callIce(target, endpointID: endpoint)
            guard let self, !Task.isCancelled, self.ownsIceEndpoint(state, target: target, endpoint: endpoint, opening: opening) else { return }
            let lifetime = result?.expiresInSeconds
            if let result {
                relayIceServers = result.iceServers.map {
                    RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
                }
                relayExpiresAt = lifetime.map { now.advanced(by: .seconds($0)) }
                for peer in peers.values { _ = peer.connection.setConfiguration(peerConfiguration()) }
            }
            let interval = result == nil ? 30 : lifetime.map { max(30, $0 - 120) } ?? 300
            let next = now.advanced(by: .seconds(interval))
            nextIceCheck = next
            iceRefreshTask = Task { [weak self] in
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, self.ownsIceEndpoint(state, target: target, endpoint: endpoint, opening: opening) else { return }
                self.iceRefreshTask = nil
                await self.refreshIce(using: state, target: target, endpoint: endpoint, opening: opening)
            }
        }
        iceRefreshTask = task
        await task.value
    }

    private func ownsIceEndpoint(_ state: CallSession, target: CallLocator, endpoint: String, opening: UUID) -> Bool {
        matchesSource(state) && !isEnding && openingID == opening && call?.locator == target &&
            localEndpointID == endpoint && ownsJoinedEndpoint
    }

    private func scheduleMediaObservation(using state: CallSession) {
        guard mediaObservationTask == nil, let target = call?.locator, let endpoint = localEndpointID else { return }
        let opening = openingID
        mediaObservationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.ownsIceEndpoint(state, target: target, endpoint: endpoint, opening: opening) else { return }
                let current = Array(self.peers)
                for (member, peer) in current {
                    guard !Task.isCancelled,
                          self.ownsIceEndpoint(state, target: target, endpoint: endpoint, opening: opening) else { return }
                    guard self.currentPeer(member, connection: peer.connection) != nil else { continue }
                    if self.mediaLease != nil, self.currentMember.map({ $0 < member }) == true {
                        await self.offerPeer(to: member, peer: peer.connection, using: state)
                    }
                    await self.observeConnectedPeer(member, connection: peer.connection, using: state)
                }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func observeConnectedPeer(_ member: MemberIdentity, connection: RTCPeerConnection,
                                      using state: CallSession) async {
        guard matchesSource(state), !isEnding, let target = call?.locator,
              let peer = currentPeer(member, connection: connection), connection.connectionState == .connected else { return }
        let now = ContinuousClock.now
        if let next = peer.nextMediaReport, next > now { return }
        peers[member]?.nextMediaReport = now.advanced(by: .seconds(60))
        do { try await state.observeCallMedia(target, endpointID: peer.localEndpointID, peerID: peer.remoteEndpointID) }
        catch {
            if currentPeer(member, connection: connection) != nil {
                peers[member]?.nextMediaReport = now.advanced(by: .seconds(15))
            }
            if let failure = error as? BasstokAPIError, [401, 403, 404].contains(failure.status) {
                await refresh(using: state)
            }
        }
    }

    private func peer(for participant: CallParticipant) throws -> RTCPeerConnection {
        guard ownsJoinedEndpoint, let localEndpointID, let remoteEndpointID = participant.endpointID else { throw CancellationError() }
        if let existing = peers[participant.member], existing.remoteEndpointID == remoteEndpointID { return existing.connection }
        guard let factory, let state = source, mediaLease != nil, !leaving else { throw CancellationError() }
        let delegate = CallPeerDelegate(owner: self, member: participant.member, source: state)
        guard let peer = factory.peerConnection(
            with: peerConfiguration(), constraints: constraints, delegate: delegate
        ) else { throw BasstokTransportError.mediaCaptureFailed }
        if let localAudio { peer.add(localAudio, streamIds: ["basstok"] ) }
        if let localVideo { peer.add(localVideo, streamIds: ["basstok"] ) }
        peers[participant.member] = Peer(localEndpointID: localEndpointID, remoteEndpointID: remoteEndpointID,
            connection: peer, delegate: delegate)
        return peer
    }

    private func sendSignal(_ target: CallLocator, to member: MemberIdentity,
                            peer: RTCPeerConnection, using state: CallSession, mutation: CallSignalMutation) async throws {
        try requireSource(state)
        guard let endpoint = currentPeer(member, connection: peer),
              endpoint.localEndpointID == mutation.fromEndpointID, endpoint.remoteEndpointID == mutation.toEndpointID else { return }
        let capturedOpening = openingID
        do {
            let next = try await state.sendCallSignalWithRetry(target, mutation: mutation) {
                try self.requireSource(state)
                guard self.openingID == capturedOpening, self.call?.locator == target, mutation.to == member,
                      let current = self.currentPeer(member, connection: peer),
                      current.localEndpointID == endpoint.localEndpointID,
                      current.remoteEndpointID == endpoint.remoteEndpointID else { throw CancellationError() }
            }
            try requireSource(state)
            guard currentPeer(member, connection: peer) != nil else { return }
            if !next.status.isActive || next.endpointState != .thisSession ||
                next.participants.first(where: { $0.member == state.member })?.endpointID != endpoint.localEndpointID ||
                next.participants.first(where: { $0.member == member })?.endpointID != endpoint.remoteEndpointID {
                try await apply(next, using: state)
            }
        } catch {
            try requireSource(state)
            guard currentPeer(member, connection: peer) != nil else { return }
            if let failure = error as? BasstokAPIError, failure.status == 409,
               failure.code == "call_update_in_progress", failure.retryable {
                throw failure // Exhausted contention must not silently discard this signal.
            }
            if let failure = error as? BasstokAPIError, failure.status == 403 || failure.status == 409 {
                // A rejected captured generation triggers one authorized read,
                // never a retry rebound to the server's replacement endpoint.
                await refresh(using: state)
            } else { throw error }
        }
    }

    private func offerPeer(
        to member: MemberIdentity, peer: RTCPeerConnection, using state: CallSession
    ) async {
        guard matchesSource(state), mediaLease != nil, !isEnding,
              let target = call?.locator, let endpoint = currentPeer(member, connection: peer) else { return }
        let now = ContinuousClock.now
        if let next = endpoint.nextRecovery, next > now { return }
        let restarting = endpoint.sentOffer
        if restarting {
            guard needsIceRecovery(endpoint, now: now), peer.signalingState == .stable else { return }
            peers[member]?.nextRecovery = now.advanced(by: .seconds(30))
            await refreshIce(using: state, target: target, endpoint: endpoint.localEndpointID,
                             opening: openingID, recovering: true)
            guard let current = currentPeer(member, connection: peer), needsIceRecovery(current, now: .now) else { return }
        }
        peers[member]?.nextRecovery = now.advanced(by: .seconds(30))
        peers[member]?.sentOffer = true
        peers[member]?.descriptionSent = false
        peers[member]?.pendingLocalCandidates.removeAll()
        do {
            if restarting { peer.restartIce() }
            let description = try await offer(peer)
            try await sendDescription(description, to: member, peer: peer, using: state, kind: .offer)
        } catch {
            guard matchesSource(state), !isEnding, currentPeer(member, connection: peer) != nil else { return }
            if peer.signalingState == .haveLocalOffer {
                try? await setLocal(RTCSessionDescription(type: .rollback, sdp: ""), on: peer)
            }
            guard currentPeer(member, connection: peer) != nil else { return }
            peers[member]?.sentOffer = false
            status = localized("Reconnecting…")
        }
    }

    private func needsIceRecovery(_ peer: Peer, now: ContinuousClock.Instant) -> Bool {
        peer.connection.iceConnectionState == .failed ||
            (peer.connection.iceConnectionState == .disconnected &&
                peer.disconnectedAt.map { $0.advanced(by: .seconds(8)) <= now } == true)
    }

    private func sendDescription(
        _ description: RTCSessionDescription, to member: MemberIdentity, peer: RTCPeerConnection,
        using state: CallSession, kind: CallSignalKind
    ) async throws {
        try requireSource(state)
        guard let call, let endpoint = currentPeer(member, connection: peer) else { return }
        try await setLocal(description, on: peer)
        try requireSource(state)
        guard currentPeer(member, connection: peer) != nil else { return }
        try await sendSignal(
            call.locator, to: member, peer: peer, using: state,
            mutation: CallSignalMutation(
                id: randomSignalID(), kind: kind, to: member,
                fromEndpointID: endpoint.localEndpointID, toEndpointID: endpoint.remoteEndpointID,
                sessionDescription: description.sdp, candidate: nil,
                sdpMid: nil, sdpMLineIndex: nil
            )
        )
        try requireSource(state)
        guard let latest = currentPeer(member, connection: peer) else { return }
        peers[member]?.descriptionSent = true
        peers[member]?.pendingLocalCandidates.removeAll()
        for candidate in latest.pendingLocalCandidates {
            await sendCandidate(candidate, to: member, peer: peer, using: state)
        }
    }

    private func apply(_ signal: CallSignal, using state: CallSession) async throws {
        try requireSource(state)
        guard let call, ownsJoinedEndpoint, signal.to == currentMember, signal.from != currentMember,
              signal.toEndpointID == localEndpointID,
              let participant = call.participants.first(where: {
            $0.member == signal.from && $0.joined && $0.endpointID == signal.fromEndpointID
        }) else { return }
        let peer = try peer(for: participant)
        guard let endpoint = currentPeer(participant.member, connection: peer) else { throw CancellationError() }
        switch signal.kind {
        case .offer:
            guard let sdp = signal.sessionDescription else {
                throw BasstokTransportError.invalidResponse
            }
            if endpoint.descriptionSent {
                await refreshIce(using: state, target: call.locator, endpoint: endpoint.localEndpointID,
                                 opening: openingID, recovering: true)
                guard currentPeer(participant.member, connection: peer) != nil else { return }
            }
            peers[participant.member]?.descriptionSent = false
            peers[participant.member]?.pendingLocalCandidates.removeAll()
            try await setRemote(
                RTCSessionDescription(type: .offer, sdp: sdp), on: peer
            )
            try requireSource(state)
            guard currentPeer(participant.member, connection: peer) != nil else { return }
            try await addPendingCandidates(for: participant.member, to: peer)
            let answer = try await answer(peer)
            try await sendDescription(answer, to: participant.member, peer: peer, using: state, kind: .answer)
        case .answer:
            guard peer.signalingState == .haveLocalOffer else { return }
            guard let sdp = signal.sessionDescription else {
                throw BasstokTransportError.invalidResponse
            }
            try await setRemote(
                RTCSessionDescription(type: .answer, sdp: sdp), on: peer
            )
            try requireSource(state)
            guard currentPeer(participant.member, connection: peer) != nil else { return }
            try await addPendingCandidates(for: participant.member, to: peer)
        case .iceCandidate:
            guard let candidate = signal.candidate,
                  let line = signal.sdpMLineIndex,
                  line <= UInt32(Int32.max)
            else { throw BasstokTransportError.invalidResponse }
            let value = RTCIceCandidate(
                sdp: candidate, sdpMLineIndex: Int32(line), sdpMid: signal.sdpMid
            )
            if peer.remoteDescription == nil {
                if endpoint.pendingCandidates.count < 128 { peers[participant.member]?.pendingCandidates.append(value) }
            } else {
                try? await add(value, to: peer)
            }
        }
    }

    fileprivate func sendCandidate(
        _ candidate: RTCIceCandidate, to member: MemberIdentity, peer: RTCPeerConnection, using state: CallSession
    ) async {
        guard let call, matchesSource(state), !isEnding, candidate.sdpMLineIndex >= 0,
              let endpoint = currentPeer(member, connection: peer) else { return }
        if !endpoint.descriptionSent {
            if endpoint.pendingLocalCandidates.count < 128 { peers[member]?.pendingLocalCandidates.append(candidate) }
            return
        }
        do {
            try await sendSignal(
                call.locator, to: member, peer: peer, using: state,
                mutation: CallSignalMutation(
                    id: randomSignalID(), kind: .iceCandidate,
                    to: member, fromEndpointID: endpoint.localEndpointID, toEndpointID: endpoint.remoteEndpointID,
                    sessionDescription: nil,
                    candidate: candidate.sdp, sdpMid: candidate.sdpMid,
                    sdpMLineIndex: UInt32(candidate.sdpMLineIndex)
                )
            )
        } catch {
            if matchesSource(state), !isEnding, currentPeer(member, connection: peer) != nil { status = localized("Reconnecting…") }
        }
    }

    fileprivate func receivedVideo(_ track: RTCVideoTrack, from member: MemberIdentity, peer: RTCPeerConnection, using state: CallSession) {
        guard matchesSource(state), !isEnding, currentPeer(member, connection: peer) != nil else { return }
        // Call media is immutable;
        // accepting peer signaling does not upgrade an audio Call to video.
        guard call?.media == .video else { track.isEnabled = false; return }
        remoteVideos[member] = track
    }

    func peerConnectionStateChanged(member: MemberIdentity, peer: RTCPeerConnection, using state: CallSession) {
        guard matchesSource(state), !isEnding, currentPeer(member, connection: peer) != nil,
              call?.participants.contains(where: { $0.member == member && $0.joined }) == true else { return }
        // Re-read after the MainActor hop: callback payloads may already be old.
        let connectionState = peer.connectionState
        if connectionState == .disconnected, peers[member]?.disconnectedAt == nil {
            peers[member]?.disconnectedAt = .now
        } else if connectionState != .disconnected {
            peers[member]?.disconnectedAt = nil
        }
        if connectionState == .failed, mediaLease != nil, currentMember.map({ $0 < member }) == true {
            Task { await offerPeer(to: member, peer: peer, using: state) }
        }
        refreshConnectionPresentation()
        if connectionState == .connected, mediaLease != nil {
            peers[member]?.nextRecovery = nil
            peers[member]?.nextMediaReport = nil
            Task { await observeConnectedPeer(member, connection: peer, using: state) }
        }
    }


    private(set) var source: CallSession?

    func waitForAudioHandoff(openingID: UUID) async throws -> MediaOwnership.Lease {
        guard let session = source, let lease = mediaLease,
              isCurrentSystemCall(session, openingID: openingID) else { throw CancellationError() }
        try await MediaOwnership.shared.waitForAudioHandoff(for: lease)
        try await session.requireCurrent()
        try Task.checkCancellation()
        guard mediaLease == lease, MediaOwnership.shared.owner == lease,
              isCurrentSystemCall(session, openingID: openingID) else { throw CancellationError() }
        return lease
    }

    private func prepareLocalMedia(_ media: CallMedia) async throws {
        guard !leaving, endingTask == nil, mediaPreparation == nil, mediaStopping == nil else { throw CancellationError() }
        guard localAudio == nil else { return }
        if mediaLease == nil { mediaLease = try MediaOwnership.shared.acquire(.webRTC) }
        let opening = openingID
        let preparing = Task {
            _ = try await waitForAudioHandoff(openingID: opening)
            try await buildLocalMedia(media)
        }
        mediaPreparation = preparing
        defer { mediaPreparation = nil }
        try await preparing.value
        try Task.checkCancellation()
        guard !isEnding, source?.revoked == false else { throw CancellationError() }
    }

    private func buildLocalMedia(_ media: CallMedia) async throws {
        guard let session = source else { throw CancellationError() }
        try await session.requireCurrent()
        try requireSource(session)
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw BasstokTransportError.mediaPermissionDenied
        }
        try await session.requireCurrent()
        try Task.checkCancellation()
        guard !isEnding, source?.revoked == false else { throw CancellationError() }
        _ = Self.initializeSSL
        guard let system, mayLeaveEndpoint, call?.endpointState != .otherSession else { throw CancellationError() }
        try await system.prepareNativeAudio(self, openingID: openingID)
        let factory = RTCPeerConnectionFactory()
        self.factory = factory
        let audioSource = factory.audioSource(with: constraints)
        localAudio = factory.audioTrack(with: audioSource, trackId: "audio")
        microphoneEnabled = true
        if media == .video {
            let videoSource = try await startVideoCapture(factory, using: session)
            try await session.requireCurrent()
            try Task.checkCancellation()
            guard !isEnding, source?.revoked == false else { throw CancellationError() }
            let track = factory.videoTrack(with: videoSource, trackId: "video")
            localVideo = track
            cameraEnabled = true
        }
    }

    private func startVideoCapture(_ factory: RTCPeerConnectionFactory, using session: CallSession) async throws -> RTCVideoSource {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw BasstokTransportError.mediaPermissionDenied
        }
        try await session.requireCurrent()
        try Task.checkCancellation()
        guard !isEnding, source?.revoked == false else { throw CancellationError() }
        let videoSource = factory.videoSource()
        let capturer = RTCCameraVideoCapturer(delegate: videoSource)
        guard let device = RTCCameraVideoCapturer.captureDevices().first(where: {
            $0.position == .front
        }) ?? RTCCameraVideoCapturer.captureDevices().first else {
            throw BasstokTransportError.mediaCaptureFailed
        }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        guard let format = formats.filter({ format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dimensions.width <= 1_280 && dimensions.height <= 720
        }).max(by: { lhs, rhs in
            let left = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let right = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return left.width * left.height < right.width * right.height
        }) ?? formats.first else {
            throw BasstokTransportError.mediaCaptureFailed
        }
        let fps = min(
            24,
            Int(format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 24)
        )
        cameraCapturer = capturer
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            capturer.startCapture(with: device, format: format, fps: fps) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
        return videoSource
    }

    private func applyBandwidthLimit() {
        guard !peers.isEmpty else { return }
        let perPeer = Int(outboundKbps) * 1_000 / peers.count
        for peer in peers.values {
            _ = peer.connection.setBweMinBitrateBps(
                nil, currentBitrateBps: nil,
                maxBitrateBps: NSNumber(value: perPeer)
            )
            for sender in peer.connection.senders {
                guard let track = sender.track else { continue }
                let parameters = sender.parameters
                let audioReserve = min(48_000, perPeer)
                for encoding in parameters.encodings {
                    encoding.maxBitrateBps = NSNumber(
                        value: track.kind == kRTCMediaStreamTrackKindAudio
                            ? audioReserve : max(64_000, perPeer - audioReserve)
                    )
                }
                sender.parameters = parameters
            }
        }
    }

    private func finishRecording(using state: CallSession) async {
        if let recordingStartTask {
            _ = await recordingStartTask.result
            self.recordingStartTask = nil
        }
        if let recordingStopTask {
            await recordingStopTask.value
            return
        }
        let stopping = Task { await finishRecordingWork(using: state) }
        recordingStopTask = stopping
        await stopping.value
        recordingStopTask = nil
    }

    private func finishRecordingWork(using state: CallSession) async {
        guard let recorder else { return }
        recorder.admission.close()
        recordingLimitTask?.cancel(); recordingLimitTask = nil
        do {
            status = localized("Saving recording…")
            let fileURL = try await recorder.stop()
            self.recorder = nil
            recordingCleanupFailed = false
            guard let fileURL else { status = localized("No recording was saved."); return }
            pendingRecording = .captured(recorder.admission.target, fileURL, StableIdentity.uuid())
            if state.revoked {
                if await state.discardCaptured(state, fileURL) { pendingRecording = nil }
                else { recordingCleanupFailed = true }
                return
            }
            if leaving { await stopLocalMedia() }
            await savePendingRecording(using: state)
        } catch {
            // Keep the exact native/file owner until stop and cleanup are proven.
            recordingCleanupFailed = true
            status = localized("Couldn’t finish closing the recording. Try again.")
        }
    }

    func retryRecordingCleanup() async {
        guard recordingCleanupFailed, let source else { return }
        await finishRecording(using: source)
        if source.revoked, case let .captured(_, file, _) = pendingRecording {
            if await source.discardCaptured(source, file) {
                pendingRecording = nil
                recordingCleanupFailed = false
            }
        }
        if leaving { await stopLocalMedia() }
    }

    func retryPendingRecording(using state: CallSession) async {
        guard !savingRecording else { return }
        await savePendingRecording(using: state)
    }

    private func savePendingRecording(using state: CallSession) async {
        guard !savingRecording, let pendingRecording else { return }
        guard matchesSource(state) else {
            status = localized("The recording is waiting to be saved.")
            return
        }
        savingRecording = true
        defer { savingRecording = false }
        status = localized("Saving recording…")
        do {
            let mutation: PendingMutation
            switch pendingRecording {
            case let .captured(target, fileURL, assetID):
                mutation = try await state.stageCallRecording(target: target, fileURL: fileURL,
                    assetID: assetID)
                guard matchesSource(state) else { throw CancellationError() }
                if self.pendingRecording?.id == assetID { self.pendingRecording = .staged(mutation) }
            case let .staged(retained): mutation = retained
            }
            _ = try await state.retryCallRecording(mutation)
            guard matchesSource(state) else { throw CancellationError() }
            if self.pendingRecording?.id == mutation.id {
                self.pendingRecording = nil
                status = localized("Recording saved.")
            }
        } catch is CancellationError {
            status = localized("The recording is waiting to be saved.")
        } catch {
            status = localized("The recording could not be saved.")
        }
    }

    private func stopLocalMedia() async {
        let opening = openingID
        let lease = mediaLease
        let stopped: Bool
        if let mediaStopping {
            stopped = await mediaStopping.value
        } else {
            let stopping = Task {
                guard openingID == opening, mediaLease == lease else { return false }
                return await stopLocalMediaWork()
            }
            mediaStopping = stopping
            stopped = await stopping.value
            // A new opening remains inadmissible until this creator clears its
            // stop handle, even if a joined waiter already released the lease.
            guard openingID == opening else { return }
            mediaStopping = nil
        }
        // Reset/deactivation can stop media while leave is still joining the
        // recorder. Every waiter rechecks release after its own join; a completed
        // media task alone does not mean the recording owner has finished.
        guard stopped, openingID == opening, mediaLease == lease else { return }
        if let mediaLease, recorder == nil, recordingStartTask == nil,
           recordingStopTask == nil, !RPScreenRecorder.shared().isRecording {
            MediaOwnership.shared.release(mediaLease)
            self.mediaLease = nil
        }
        if mediaLease == nil { system?.nativeDidClose(self, openingID: opening) }
    }

    private func stopLocalMediaWork() async -> Bool {
        if let mediaPreparation {
            mediaPreparation.cancel()
            _ = await mediaPreparation.result
        }
        localAudio?.isEnabled = false
        localAudio = nil
        localVideo?.isEnabled = false
        localVideo = nil
        if let cameraCapturer {
            await withCheckedContinuation { continuation in
                cameraCapturer.stopCapture { continuation.resume() }
            }
        }
        cameraCapturer = nil
        factory = nil
        do { try await system?.waitForNativeDeactivation(self, openingID: openingID) }
        catch {
            status = localized("Waiting for the system to finish closing the call.")
            return false // Keep the lease; a later deactivation/reset joins cleanup.
        }
        return true
    }

    private func closePeers() {
        iceRefreshTask?.cancel()
        iceRefreshTask = nil
        iceEndpointID = nil
        relayIceServers.removeAll()
        relayExpiresAt = nil
        lastIceCheck = nil
        nextIceCheck = nil
        mediaObservationTask?.cancel()
        mediaObservationTask = nil
        for peer in peers.values { peer.connection.close() }
        peers.removeAll()
        remoteVideos.removeAll()
    }

    private func callerName(in call: BasstokCall) -> String {
        call.participants.first(where: {
            $0.member == call.startedBy
        })?.displayName ?? "A member"
    }

    private func addPendingCandidates(
        for member: MemberIdentity, to peer: RTCPeerConnection
    ) async throws {
        guard let endpoint = currentPeer(member, connection: peer) else { throw CancellationError() }
        peers[member]?.pendingCandidates.removeAll()
        for candidate in endpoint.pendingCandidates {
            guard currentPeer(member, connection: peer) != nil else { return }
            try? await add(candidate, to: peer)
        }
    }

    private func offer(_ peer: RTCPeerConnection) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { continuation in
            peer.offer(for: constraints) { description, error in
                if let error { continuation.resume(throwing: error) }
                else if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: BasstokTransportError.invalidResponse) }
            }
        }
    }

    private func answer(_ peer: RTCPeerConnection) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { continuation in
            peer.answer(for: constraints) { description, error in
                if let error { continuation.resume(throwing: error) }
                else if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: BasstokTransportError.invalidResponse) }
            }
        }
    }

    private func setLocal(
        _ description: RTCSessionDescription, on peer: RTCPeerConnection
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(description) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private func setRemote(
        _ description: RTCSessionDescription, on peer: RTCPeerConnection
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(description) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private func add(
        _ candidate: RTCIceCandidate, to peer: RTCPeerConnection
    ) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            peer.add(candidate) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private func randomSignalID() -> String {
        (0 ..< 32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max))
        }.joined()
    }
}

private final class CallPeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private weak var owner: CallRuntime?
    private let member: MemberIdentity
    private weak var source: CallSession?

    init(owner: CallRuntime, member: MemberIdentity, source: CallSession) {
        self.owner = owner
        self.member = member
        self.source = source
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let box = UncheckedSendable(candidate)
        let peer = UncheckedSendable(peerConnection)
        let member = self.member
        Task { @MainActor [weak owner, weak source] in
            guard let source else { return }
            await owner?.sendCandidate(box.value, to: member, peer: peer.value, using: source)
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didAdd rtpReceiver: RTCRtpReceiver,
        streams mediaStreams: [RTCMediaStream]
    ) {
        guard let track = rtpReceiver.track as? RTCVideoTrack else { return }
        let box = UncheckedSendable(track)
        let peer = UncheckedSendable(peerConnection)
        let member = self.member
        Task { @MainActor [weak owner, weak source] in
            guard let source else { return }
            owner?.receivedVideo(box.value, from: member, peer: peer.value, using: source)
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange _: RTCPeerConnectionState
    ) {
        // Change signal only; the current native value is read on MainActor.
        let peer = UncheckedSendable(peerConnection)
        let member = self.member
        Task { @MainActor [weak owner, weak source] in
            guard let source else { return }
            owner?.peerConnectionStateChanged(member: member, peer: peer.value, using: source)
        }
    }
}

private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

// A one-shot sample admission tied to the exact recording target. Closing is
// synchronous and irreversible, and joins any in-flight sample consumption.
final class CallRecordingAdmission: Sendable {
    private enum Phase: Sendable, Equatable { case starting, recording, closed }
    nonisolated let target: CallRecordingTarget
    nonisolated private let phase = Mutex(Phase.starting)
    nonisolated init(target: CallRecordingTarget) { self.target = target }
    nonisolated func didStart(for target: CallRecordingTarget) -> Bool {
        phase.withLock {
            guard self.target == target, $0 == .starting else { return false }
            $0 = .recording
            return true
        }
    }
    nonisolated var acceptsSamples: Bool { phase.withLock { $0 == .recording } }
    nonisolated func withSample(for target: CallRecordingTarget, _ consume: () -> Void) {
        phase.withLock { value in
            guard self.target == target, value == .recording else { return }
            consume()
        }
    }
    nonisolated func close() { phase.withLock { $0 = .closed } }
}


private final class CallEndpointRecorder: @unchecked Sendable {
    let admission: CallRecordingAdmission
    private let media: CallMedia
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput?
    private let audioInput: AVAssetWriterInput
    private let outputURL: URL
    private let queue = DispatchQueue(label: "com.basstok.call-recording")
    private var sessionStarted = false
    private var stopped = false

    @MainActor
    init(target: CallRecordingTarget) throws {
        admission = CallRecordingAdmission(target: target)
        let media = target.media
        let suffix = media == .video ? "mp4" : "m4a"
        let fileManager = FileManager.default
        let directory = fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent(
            "PendingCallRecordings", isDirectory: true
        ) ?? fileManager.temporaryDirectory
            .appendingPathComponent("PendingCallRecordings", isDirectory: true)
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let newOutputURL = directory
            .appendingPathComponent("basstok-call-\(UUID().uuidString).\(suffix)")
        let newWriter = try AVAssetWriter(
            outputURL: newOutputURL, fileType: media == .video ? .mp4 : .m4a
        )
        let newVideoInput: AVAssetWriterInput?
        if media == .video {
            let bounds = UIScreen.main.nativeBounds
            let rawWidth = max(480, Int(bounds.width))
            let rawHeight = max(640, Int(bounds.height))
            let width = rawWidth - rawWidth % 2
            let height = rawHeight - rawHeight % 2
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: 2_000_000,
                        AVVideoMaxKeyFrameIntervalKey: 60,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
                    ],
                ]
            )
            input.expectsMediaDataInRealTime = true
            guard newWriter.canAdd(input) else {
                throw BasstokTransportError.mediaCaptureFailed
            }
            newWriter.add(input)
            newVideoInput = input
        } else {
            newVideoInput = nil
        }
        let newAudioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 96_000,
            ]
        )
        newAudioInput.expectsMediaDataInRealTime = true
        guard newWriter.canAdd(newAudioInput) else {
            throw BasstokTransportError.mediaCaptureFailed
        }
        newWriter.add(newAudioInput)
        self.media = media
        outputURL = newOutputURL
        writer = newWriter
        videoInput = newVideoInput
        audioInput = newAudioInput
    }

    func start() async throws {
        let screenRecorder = RPScreenRecorder.shared()
        try Task.checkCancellation()
        guard screenRecorder.isAvailable else {
            throw BasstokTransportError.mediaCaptureFailed
        }
        screenRecorder.isMicrophoneEnabled = true
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            screenRecorder.startCapture { [weak self] sample, type, error in
                guard let self, error == nil else { return }
                self.consume(sample, type: type)
            } completionHandler: { [admission] error in
                if let error { admission.close(); continuation.resume(throwing: error) }
                else if admission.didStart(for: admission.target) { continuation.resume(returning: ()) }
                else { continuation.resume(throwing: CancellationError()) }
            }
        }
    }

    private func consume(_ sample: CMSampleBuffer, type: RPSampleBufferType) {
        // Admission serializes writes and joins an in-flight append before
        // close returns. Consume the borrowed sample without an encoder queue.
        admission.withSample(for: admission.target) { append(sample, type: type) }
    }

    func stop() async throws -> URL? {
        admission.close()
        try await stopCapture()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { self.finishFile(continuation) }
        }
    }

    private func stopCapture() async throws {
        if RPScreenRecorder.shared().isRecording {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                RPScreenRecorder.shared().stopCapture { error in
                    if let error, RPScreenRecorder.shared().isRecording { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: ()) }
                }
            }
        }
    }

    private func finishFile(_ continuation: CheckedContinuation<URL?, Error>) {
        if writer.status == .completed { continuation.resume(returning: outputURL); return }
        guard sessionStarted, writer.status == .writing else {
            discardUnfinished(continuation)
            return
        }
        if !stopped {
            stopped = true
            videoInput?.markAsFinished(); audioInput.markAsFinished()
        }
        writer.finishWriting {
            self.queue.async {
                if self.writer.status == .completed { continuation.resume(returning: self.outputURL) }
                else { self.discardUnfinished(continuation) }
            }
        }
    }

    private func discardUnfinished(_ continuation: CheckedContinuation<URL?, Error>) {
        stopped = true
        if writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
        do {
            try FileManager.default.removeItem(at: outputURL)
            continuation.resume(returning: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            continuation.resume(returning: nil)
        } catch { continuation.resume(throwing: error) }
    }

    private func append(_ sample: CMSampleBuffer, type: RPSampleBufferType) {
        guard !stopped, CMSampleBufferDataIsReady(sample) else { return }
        let input: AVAssetWriterInput?
        switch type {
        case .video where media == .video: input = videoInput
        case .audioMic: input = audioInput
        default: input = nil
        }
        guard let input else { return }
        if !sessionStarted {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
            sessionStarted = true
        }
        if input.isReadyForMoreMediaData { input.append(sample) }
    }
}
