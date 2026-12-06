import AVFoundation
import Combine
@preconcurrency import CallKit
import Foundation
import Observation
import UIKit
@preconcurrency import PushKit
@preconcurrency import WebRTC


struct PhoneWake: Sendable, Equatable {
    let accountID: String
    let memberID: String
    let callID: String
    let expires: Date
    var key: String { [accountID, memberID, callID].joined(separator: ":") }

    init?(_ payload: [AnyHashable: Any], now: Date = Date()) {
        guard Set(payload.keys.compactMap { $0 as? String }) ==
                ["aps", "type", "account_id", "member_id", "call_id", "expires_at"],
              payload.count == 6, (payload["aps"] as? [String: Any])?.isEmpty == true,
              payload["type"] as? String == "phone_call",
              let account = payload["account_id"] as? String, ActivityPush.validReference(account),
              let member = payload["member_id"] as? String, ActivityPush.validReference(member), member.utf8.count <= 128,
              let call = payload["call_id"] as? String, call.utf8.count == 64,
              call.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let timestamp = payload["expires_at"] as? String, timestamp.utf8.count <= 40,
              timestamp.hasSuffix("Z"), let expires = Self.date(timestamp),
              expires > now, expires.timeIntervalSince(now) <= 45 else { return nil }
        accountID = account
        memberID = member
        callID = call
        self.expires = expires
    }

    fileprivate static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}

// A wake is a bounded reference, never authority.
struct NativeCallWake: Sendable, Equatable {
    let accountID: String
    let memberID: String
    let call: CallLocator
    let expires: Date

    init?(_ payload: [AnyHashable: Any], now: Date = Date()) {
        guard payload.count == 7, Set(payload.keys.compactMap { $0 as? String }) ==
                ["aps", "type", "account_id", "member_id", "owner_account_id", "call_id", "expires_at"],
              (payload["aps"] as? [String: Any])?.isEmpty == true, payload["type"] as? String == "native_call",
              let account = payload["account_id"] as? String, ActivityPush.validReference(account), account.utf8.count <= 128,
              let member = payload["member_id"] as? String, ActivityPush.validReference(member), member.utf8.count <= 128,
              let owner = payload["owner_account_id"] as? String, ActivityPush.validReference(owner), owner.utf8.count <= 128,
              let id = payload["call_id"] as? String, CallLocator.validCallID(id),
              let timestamp = payload["expires_at"] as? String, timestamp.utf8.count <= 40, timestamp.hasSuffix("Z"),
              let expires = PhoneWake.date(timestamp), expires > now, expires.timeIntervalSince(now) <= 45 else { return nil }
        accountID = account; memberID = member
        call = .init(ownerAccountID: owner, callID: id); self.expires = expires
    }

    func key(for account: PushAccount) -> String {
        ["native", account.origin.absoluteString, account.registrationID, call.ownerAccountID, call.callID].joined(separator: "|")
    }

    // Consent/recording freeze membership; a declined or stopped attempt does not.
    static func permitsInvitation(recording: CallRecordingStatus) -> Bool {
        switch recording {
        case .off, .declined: return true
        case .awaitingConsent, .recording: return false
        }
    }
}

@MainActor @Observable
final class PhoneAudioActivation {
    enum Route { case telephone, native(CallMedia) }
    private let route: Route
    private(set) var active = false
    private var closed = false
    private var platformActive = false
    private var activationExpected = false
    private var prepared = false
    var awaitsDeactivation: Bool { platformActive || activationExpected }
    private var waiter: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    private var deactivation: CheckedContinuation<Void, Error>?
    private var deactivationDeadline: Task<Void, Never>?
    let feedback: PhoneCallFeedback
    private let receiver: () -> Bool
    private let proximity: (Bool) -> Void
    private var routeObservation: AnyCancellable?

    init(route: Route = .telephone, feedback: PhoneCallFeedback = PhoneCallFeedback(),
         receiver: @escaping () -> Bool = {
             AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInReceiver }
         }, proximity: @escaping (Bool) -> Void = { UIDevice.current.isProximityMonitoringEnabled = $0 }) {
        self.feedback = feedback
        self.route = route
        self.receiver = receiver
        self.proximity = proximity
        routeObservation = NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshRoute() }
            }
    }

    func refreshRoute() {
        guard !closed else { return }
        proximity(active && receiver())
    }

    func activate() {
        guard case .telephone = route else { return }
        platformActive = true
        guard !closed else { return }
        active = true
        feedback.activate()
        refreshRoute()
        finish(nil)
    }

    func close(_ failure: any Error = CancellationError()) {
        guard !closed else { return }
        if case .native = route, prepared { RTCAudioSession.sharedInstance().isAudioEnabled = false }
        feedback.end()
        closed = true
        active = false
        routeObservation = nil
        proximity(false)
        finish(failure)
    }

    func deactivate() {
        if case .native = route, platformActive {
            RTCAudioSession.sharedInstance().isAudioEnabled = false
            RTCAudioSession.sharedInstance().audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        }
        platformActive = false
        activationExpected = false
        close()
        deactivationDeadline?.cancel()
        deactivationDeadline = nil
        deactivation?.resume()
        deactivation = nil
    }

    func suspendTelephoneAudio() {
        guard case .telephone = route, !closed else { return }
        platformActive = false
        active = false
        feedback.end()
        proximity(false)
    }

    func waitForDeactivation(timeout: Duration = .seconds(10)) async throws {
        guard awaitsDeactivation else { return }
        guard deactivation == nil else { throw PhoneEndpointError.alreadyStarted }
        try await withCheckedThrowingContinuation { continuation in
            deactivation = continuation
            deactivationDeadline = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                deactivation?.resume(throwing: PhoneEndpointError.invalidAnswer)
                deactivation = nil
                deactivationDeadline = nil
            }
        }
    }

    func prepare() throws {
        guard !closed else { throw CancellationError() }
        switch route {
        case .telephone:
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        case let .native(media):
            let rtc = RTCAudioSession.sharedInstance()
            rtc.isAudioEnabled = false
            rtc.useManualAudio = true
            rtc.lockForConfiguration()
            defer { rtc.unlockForConfiguration() }
            try rtc.setCategory(AVAudioSession.Category.playAndRecord,
                mode: media == .video ? AVAudioSession.Mode.videoChat : .voiceChat,
                options: [.allowBluetooth])
        }
        prepared = true
    }

    func fulfillNativeAction(_ action: CXCallAction) throws {
        guard case .native = route, prepared, !closed, !activationExpected, !action.isComplete else { throw CancellationError() }
        activationExpected = true
        action.fulfill()
    }

    // CallKit carries no call UUID in audio callbacks. Keep this exact activation
    // alive through retirement; a successor cannot enter before deactivation.
    func observeNativeActivation() {
        guard case .native = route, activationExpected, !platformActive else { return }
        platformActive = true
        RTCAudioSession.sharedInstance().audioSessionDidActivate(AVAudioSession.sharedInstance())
    }

    func enableNativeAudio() {
        guard case .native = route, prepared, platformActive, !closed else { return }
        RTCAudioSession.sharedInstance().isAudioEnabled = true
        active = true
        refreshRoute()
        finish(nil)
    }

    func wait(timeout: Duration = .seconds(10)) async throws {
        guard !closed else { throw CancellationError() }
        if active { return }
        guard waiter == nil else { throw PhoneEndpointError.alreadyStarted }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
                deadline = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    close(PhoneEndpointError.invalidAnswer)
                }
            }
        } onCancel: { Task { @MainActor in self.close() } }
    }

    private func finish(_ error: Error?) {
        deadline?.cancel()
        deadline = nil
        let pending = waiter
        waiter = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
}

@MainActor
final class SystemPhone: NSObject, @preconcurrency CXProviderDelegate, @preconcurrency PKPushRegistryDelegate {
    private struct NativeCall {
        let runtime: CallRuntime
        let source: CallSession
        let openingID: UUID
        let provider: CXProvider
        let incoming: Bool
        var retiring = false
        var connectedReported = false
    }
    private struct NativeWakeOpening {
        let wake: NativeCallWake
        let account: PushAccount
    }
    private enum Route { case telephone, nativeWake(NativeWakeOpening), native(NativeCall) }
    private var route: Route?
    private(set) var provider: CXProvider
    private let controller = CXCallController()
    private var registry: PKPushRegistry?
    private var owner: () -> ForegroundPhone? = { nil }
    private var authorize: ((PhoneWake) async throws -> PhoneCall)?
    private var wakeAdmitted: () -> Void = {}
    private var ended: () -> Void = {}
    private var tokenChanged: (Data?) async -> Void = { _ in }
    private weak var nativeState: AppState?
    private let reportIncoming: ((UUID, CXCallUpdate, @escaping @Sendable (Error?) -> Void) -> Void)?
    private let reportEnded: ((UUID) -> Void)?
    private let transaction: ((CXTransaction, @escaping @Sendable (Error?) -> Void) -> Void)?
    private let speakerOverride: (Bool) throws -> Void
    private let readsSpeaker: () -> Bool


    struct ControlIdentity: Equatable {
        fileprivate let callID: UUID
        fileprivate let ownerID: ObjectIdentifier
    }
    private(set) var uuid: UUID?
    private var reference: String?
    private var referenceKey: String?
    private var pendingAction: CXAction?
    private var outgoing: (() -> Void)?
    private var wakeTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var recent: [String: Date] = [:]
    private var authorizingWake = false
    private var heldTelephoneCall: UUID?
    private(set) var audio = PhoneAudioActivation()
    var hasCall: Bool { uuid != nil }
    var hasTelephoneCall: Bool { uuid != nil && telephoneRoute }

    private var telephoneRoute: Bool {
        switch route {
        case .native, .nativeWake: return false
        case .telephone, nil: return true
        }
    }

    private var canBeginCall: Bool {
        uuid == nil && route == nil && !audio.awaitsDeactivation && owner()?.hasOwnedAttempt != true &&
            (MediaOwnership.shared.owner == nil || MediaOwnership.shared.owner?.kind == .localAudio)
    }

    private func nativeCall(for runtime: CallRuntime, openingID: UUID) -> NativeCall? {
        guard case let .native(call) = route, call.runtime === runtime, call.openingID == openingID else { return nil }
        return call
    }

    private func traceNative(_ phase: String, callbackProvider: CXProvider? = nil, completionCurrent: Bool = true,
                             action: CXCallAction? = nil, error: Error? = nil) {
    }

    func beginNative(_ runtime: CallRuntime, source: CallSession, openingID: UUID,
                     incoming: BasstokCall?, media: CallMedia) throws {
        guard canBeginCall, runtime.isCurrentSystemCall(source, openingID: openingID) else {
            throw MediaOwnership.AdmissionError.busy
        }
        if let incoming {
            guard incoming == runtime.call, incoming.endpointState == .unjoined,
                  incoming.status.isActive, incoming.media == media else { throw CancellationError() }
        }
        // Give this native call its own delegate lifetime after the preceding
        // route and its media lease have finished (canBeginCall).
        invalidateProvider(provider)
        let capturedProvider = provider
        let capturedProviderID = ObjectIdentifier(provider)
        let identity = UUID()
        uuid = identity
        route = .native(.init(runtime: runtime, source: source, openingID: openingID,
            provider: capturedProvider, incoming: incoming != nil))
        audio = PhoneAudioActivation(route: .native(media))
        traceNative(incoming == nil ? "outgoing-submit" : "incoming-report")
        if let incoming {
            report(identity, update: nativeUpdate(incoming, source: source, incoming: true)) { [weak self] error in
                Task { @MainActor in
                    guard let self, ObjectIdentifier(self.provider) == capturedProviderID, self.uuid == identity, case let .native(call) = self.route, !call.retiring else { return }
                    if error != nil { call.runtime.systemCallFailed(call.source, openingID: call.openingID) }
                }
            }
        } else {
            let action = CXStartCallAction(call: identity, handle: CXHandle(type: .generic, value: "Basstok"))
            action.isVideo = media == .video
            submit(action) { [weak self] error in
                Task { @MainActor in
                    guard error != nil, let self, ObjectIdentifier(self.provider) == capturedProviderID, self.uuid == identity,
                          case let .native(call) = self.route, !call.retiring else { return }
                    call.runtime.systemCallFailed(call.source, openingID: call.openingID)
                }
            }
        }
    }

    private func nativeUpdate(_ call: BasstokCall, source: CallSession, incoming: Bool) -> CXCallUpdate {
        let update = CXCallUpdate()
        let names = incoming
            ? call.participants.filter { $0.member == call.startedBy }.map(\.displayName)
            : call.participants.filter { $0.member != source.member }.map(\.displayName)
        let label = names.joined(separator: ", ")
        update.localizedCallerName = label
        update.remoteHandle = CXHandle(type: .generic, value: label)
        update.hasVideo = call.media == .video
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    func controlIdentity(for runtime: CallRuntime) -> ControlIdentity? {
        guard let uuid, let call = nativeCall(for: runtime, openingID: runtime.openingID), !call.retiring,
              runtime.isCurrentSystemCall(call.source, openingID: call.openingID) else { return nil }
        return .init(callID: uuid, ownerID: ObjectIdentifier(runtime))
    }

    func prepareNativeAudio(_ runtime: CallRuntime, openingID: UUID) async throws {
        traceNative("prepare-audio")
        let activation = audio, currentProvider = provider, identity = uuid
        let lease = try await runtime.waitForAudioHandoff(openingID: openingID)
        guard let call = nativeCall(for: runtime, openingID: openingID), !call.retiring,
              audio === activation, provider === currentProvider, uuid == identity,
              runtime.isCurrentSystemCall(call.source, openingID: openingID), runtime.ownsSystemMediaLease,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw CancellationError() }
        try audio.prepare()
        MediaOwnership.shared.audioHandoffConfigured(for: lease)
    }

    func nativeAdmitted(_ runtime: CallRuntime, openingID: UUID) throws {
        traceNative("native-admission")
        guard let call = nativeCall(for: runtime, openingID: openingID), !call.retiring,
              runtime.isCurrentSystemCall(call.source, openingID: openingID), runtime.ownsSystemMediaLease,
              let snapshot = runtime.call, runtime.ownsJoinedEndpoint,
              let uuid, let action = pendingAction as? CXCallAction, action.callUUID == uuid else { throw CancellationError() }
        provider.reportCall(with: uuid, updated: nativeUpdate(snapshot, source: call.source, incoming: call.incoming))
        if !call.incoming { provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date()) }
        try audio.fulfillNativeAction(action)
        pendingAction = nil
        traceNative("native-action-fulfilled")
    }

    func waitForNativeAudio(_ runtime: CallRuntime, openingID: UUID) async throws {
        guard let call = nativeCall(for: runtime, openingID: openingID), !call.retiring else { throw CancellationError() }
        let activation = audio
        let capturedProvider = provider
        try await activation.wait()
        traceNative("audio-wait-returned", callbackProvider: capturedProvider)
        guard provider === capturedProvider, nativeCall(for: runtime, openingID: openingID)?.retiring == false, audio === activation,
              runtime.isCurrentSystemCall(call.source, openingID: openingID) else { throw CancellationError() }
    }

    func nativeConnected(_ runtime: CallRuntime, openingID: UUID) {
        guard var call = nativeCall(for: runtime, openingID: openingID), !call.retiring, !call.connectedReported,
              runtime.isCurrentSystemCall(call.source, openingID: openingID), runtime.isConnected, audio.active,
              let uuid else { return }
        call.connectedReported = true
        route = .native(call)
        if !call.incoming { provider.reportOutgoingCall(with: uuid, connectedAt: Date()) }
    }

    func endNative(_ runtime: CallRuntime, openingID: UUID, reason: CXCallEndedReason = .remoteEnded) {
        guard var call = nativeCall(for: runtime, openingID: openingID), !call.retiring else { return }
        traceNative("native-retire")
        call.retiring = true
        route = .native(call)
        audio.close()
        pendingAction?.fail(); pendingAction = nil
        if let uuid { reportEnd(uuid, reason: reason) }
        // Retain the typed route and UUID until native teardown and the platform
        // callback both finish. In particular an old deactivation owns no successor.
    }

    func waitForNativeDeactivation(_ runtime: CallRuntime, openingID: UUID,
                                   timeout: Duration = .seconds(10)) async throws {
        guard nativeCall(for: runtime, openingID: openingID) != nil else { return }
        let activation = audio
        let retiringProvider = provider
        do { try await activation.waitForDeactivation(timeout: timeout) }
        catch {
            traceNative("deactivation-wait-failed", callbackProvider: retiringProvider, error: error)
            guard nativeCall(for: runtime, openingID: openingID)?.retiring == true,
                  provider === retiringProvider, audio === activation else { throw error }
            // Apple's invalidate() completes active calls with error and sends
            // no further delegate messages. Timeout alone proves no quiescence.
            // Replace this one slot only after invalidation; keep the route and
            // MediaOwnership lease until CallRuntime proves native teardown.
            invalidateProvider(retiringProvider)
        }
    }

    private func invalidateProvider(_ retiringProvider: CXProvider) {
        guard provider === retiringProvider else { return }
        traceNative("provider-invalidate", callbackProvider: retiringProvider)
        retiringProvider.invalidate()
        audio.deactivate()
        provider = CXProvider(configuration: Self.configuration())
        if reportIncoming == nil { provider.setDelegate(self, queue: .main) }
    }

    func nativeDidClose(_ runtime: CallRuntime, openingID: UUID) {
        guard let call = nativeCall(for: runtime, openingID: openingID), call.retiring,
              !audio.awaitsDeactivation, !runtime.ownsSystemMediaLease else { return }
        traceNative("native-teardown-complete")
        // Close the delegate lifetime before reusing the slot, including normal
        // teardown. A queued duplicate audio callback has no Call UUID to fence.
        // Timeout/reset may already have invalidated this captured provider.
        if provider === call.provider { invalidateProvider(call.provider) }
        uuid = nil
        route = nil
        ended()
    }

    func canPresent(_ call: PhoneCall, account: PushAccount? = nil) -> Bool {
        guard telephoneRoute, MediaOwnership.shared.owner?.kind != .webRTC,
              !authorizingWake, (uuid == nil && !audio.awaitsDeactivation) || reference == call.id else { return false }
        let key = account.map { [$0.accountID, $0.memberID, call.id].joined(separator: ":") }
        guard let key, key != referenceKey, let expiry = recent[key] else { return true }
        return expiry <= Date()
    }

    override convenience init() { self.init(reportIncoming: nil, reportEnded: nil) }

    init(reportIncoming: ((UUID, CXCallUpdate, @escaping @Sendable (Error?) -> Void) -> Void)?,
         reportEnded: ((UUID) -> Void)?,
         transaction: ((CXTransaction, @escaping @Sendable (Error?) -> Void) -> Void)? = nil,
         speakerOverride: @escaping (Bool) throws -> Void = {
             try AVAudioSession.sharedInstance().overrideOutputAudioPort($0 ? .speaker : .none)
         }, readsSpeaker: @escaping () -> Bool = {
             AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
         }) {
        self.reportIncoming = reportIncoming
        self.reportEnded = reportEnded
        self.transaction = transaction
        self.speakerOverride = speakerOverride
        self.readsSpeaker = readsSpeaker
        provider = CXProvider(configuration: Self.configuration())
        super.init()
        if reportIncoming == nil { provider.setDelegate(self, queue: .main) }
    }

    private static func configuration() -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic, .phoneNumber]
        configuration.includesCallsInRecents = false
        return configuration
    }

    func bind(owner: @escaping () -> ForegroundPhone?,
              authorize: @escaping (PhoneWake) async throws -> PhoneCall,
              wakeAdmitted: @escaping () -> Void = {}, ended: @escaping () -> Void = {},
              tokenChanged: @escaping (Data?) async -> Void = { _ in }) {
        self.owner = owner
        self.authorize = authorize
        self.wakeAdmitted = wakeAdmitted
        self.ended = ended
        self.tokenChanged = tokenChanged
    }

    private func report(_ identity: UUID, update: CXCallUpdate, completion: @escaping @Sendable (Error?) -> Void) {
        if let reportIncoming { reportIncoming(identity, update, completion) }
        else { provider.reportNewIncomingCall(with: identity, update: update, completion: completion) }
    }

    private func reportEnd(_ identity: UUID, reason: CXCallEndedReason = .remoteEnded) {
        if let reportEnded { reportEnded(identity) }
        else { provider.reportCall(with: identity, endedAt: Date(), reason: reason) }
    }

    private func submit(_ action: CXAction, completion: @escaping @Sendable (Error?) -> Void) {
        let request = CXTransaction(action: action)
        if let transaction { transaction(request, completion) }
        else { controller.request(request, completion: completion) }
    }

    func waitForIncomingAuthorization() async { await wakeTask?.value }

    func register() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        self.registry = registry
        registry.desiredPushTypes = [.voIP]
    }

    private func update(_ call: PhoneCall? = nil, account: PushAccount? = nil) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = owner()?.live == true && owner()?.keypadAvailable == true
        update.localizedCallerName = account?.origin.host.map { localized("External caller") + " · " + $0 } ?? localized("External caller")
        if let call, PhoneCall.validNumber(call.remoteAddress) {
            update.remoteHandle = CXHandle(type: .phoneNumber, value: call.remoteAddress)
        }
        return update
    }

    func incoming(_ call: PhoneCall, account: PushAccount? = nil) {
        let capturedProviderID = ObjectIdentifier(provider)
        guard telephoneRoute, MediaOwnership.shared.owner?.kind != .webRTC else { return }
        recent = recent.filter { $0.value > Date() }
        if let account {
            let key = [account.accountID, account.memberID, call.id].joined(separator: ":")
            referenceKey = key
            if recent[key] == nil {
                if recent.count >= 32, let oldest = recent.min(by: { $0.value < $1.value }) { recent[oldest.key] = nil }
                recent[key] = Date().addingTimeInterval(45)
            }
        }
        if reference == call.id, let uuid {
            provider.reportCall(with: uuid, updated: update(call, account: account))
            if !authorizingWake, pendingAction is CXAnswerCallAction { owner()?.answerCall() }
            return
        }
        guard uuid == nil, !audio.awaitsDeactivation else { owner()?.dismiss(); return }
        let identity = UUID()
        uuid = identity
        route = .telephone
        reference = call.id
        audio = PhoneAudioActivation()
        report(identity, update: update(call, account: account)) { [weak self] error in
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.provider) == capturedProviderID, self.uuid == identity else { return }
                if error != nil { self.end(); self.owner()?.dismiss() }
            }
        }
    }

    func receive(_ payload: [AnyHashable: Any], mustReport: Bool, completion: @escaping @Sendable () -> Void) {
        if payload["type"] as? String == "native_call" {
            receiveNative(payload, mustReport: mustReport, completion: completion)
            return
        }
        let capturedProviderID = ObjectIdentifier(provider)
        let wake = PhoneWake(payload)
        recent = recent.filter { $0.value > Date() }
        let duplicate = wake.map { recent[$0.key] != nil || referenceKey == $0.key } ?? false
        let accepted = wake != nil && !duplicate && canBeginCall && recent.count < 32
        let sameActiveCall = wake != nil && wake?.key == referenceKey && uuid != nil
        let identity = sameActiveCall ? uuid! : UUID()
        if accepted, let wake {
            authorizingWake = true
            uuid = identity
            route = .telephone
            reference = wake.callID
            referenceKey = wake.key
            recent[wake.key] = wake.expires
            audio = PhoneAudioActivation()
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, wake.expires.timeIntervalSinceNow))) } catch { return }
                guard self.map({ ObjectIdentifier($0.provider) }) == capturedProviderID, self?.uuid == identity else { return }
                self?.owner()?.dismiss()
                self?.end()
            }
        }
        if mustReport || accepted {
            report(identity, update: update()) { [weak self] error in
                completion()
                Task { @MainActor in
                    guard let self, ObjectIdentifier(self.provider) == capturedProviderID else { return }
                    if !accepted {
                        if !sameActiveCall { self.reportEnd(identity) }
                    } else if error != nil, self.uuid == identity {
                        self.owner()?.dismiss()
                        self.end()
                    }
                }
            }
        } else { completion() }
        guard accepted, let wake else { return }
        wakeTask = Task { [weak self] in
            guard let self, let authorize else { return }
            do {
                let call = try await authorize(wake)
                guard ObjectIdentifier(provider) == capturedProviderID, uuid == identity, !Task.isCancelled, wake.expires > Date() else { return }
                authorizingWake = false
                guard owner()?.admitIncoming(call) == true else { throw CancellationError() }
                incoming(call)
                wakeAdmitted()
            } catch {
                if ObjectIdentifier(provider) == capturedProviderID, uuid == identity { end(); owner()?.dismiss() }
            }
        }
    }

    func bindNative(to state: AppState) { nativeState = state }


    // One provider/UUID slot owns hydration and early actions; no media is
    // acquired until the existing runtime handles an authorized Answer.
    private func receiveNative(_ payload: [AnyHashable: Any], mustReport: Bool,
                               completion: @escaping @Sendable () -> Void) {
        let wake = NativeCallWake(payload)
        let account = wake.flatMap { nativeState?.nativeCallPushAccount(for: $0) }
        let key = wake.flatMap { wake in account.map { wake.key(for: $0) } }
        recent = recent.filter { $0.value > Date() }
        let sameActive: Bool
        if let wake, let account, case let .nativeWake(pending) = route {
            sameActive = pending.account == account && pending.wake.call == wake.call
        } else if let wake, let account, case let .native(call) = route {
            sameActive = !call.retiring && call.runtime.call?.locator == wake.call && call.source.matches(account)
        } else { sameActive = false }
        let accepted = wake != nil && account != nil && key.map { recent[$0] == nil } == true &&
            canBeginCall && nativeState?.callRuntime.occupied == false && recent.count < 32
        // NO is not an authorization failure. Valid fresh hints take the same
        // incoming path; foreground/SSE duplicates, busy or delayed hints need
        // neither another ring nor hydration when Apple requires no report.
        guard accepted || mustReport else { completion(); return }
        if accepted { invalidateProvider(provider) }
        let capturedProvider = provider
        let identity = sameActive ? uuid! : UUID()
        if accepted, let wake, let account, let key {
            uuid = identity
            route = .nativeWake(.init(wake: wake, account: account))
            recent[key] = wake.expires
            audio = PhoneAudioActivation(route: .native(.audio))
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, wake.expires.timeIntervalSinceNow))) } catch { return }
                guard let self, provider === capturedProvider, uuid == identity else { return }
                cancelPendingNativeWake(reason: .unanswered)
            }
        }
        let update = CXCallUpdate()
        update.localizedCallerName = localized("Basstok call")
        update.remoteHandle = CXHandle(type: .generic, value: localized("Basstok call"))
        update.supportsHolding = false; update.supportsGrouping = false
        update.supportsUngrouping = false; update.supportsDTMF = false
        // Synchronous report invocation precedes hydration and every await.
        // Caller's completion belongs to this report even if its slot retires.
        report(identity, update: update) { [weak self] error in
            completion()
            Task { @MainActor in
                guard let self, self.provider === capturedProvider else { return }
                if !accepted {
                    if !sameActive, self.uuid != identity { self.reportEnd(identity, reason: wake == nil ? .failed : .unanswered) }
                } else if error != nil, self.uuid == identity {
                    if case .nativeWake = self.route { self.cancelPendingNativeWake() }
                    else if case let .native(call) = self.route {
                        self.endNative(call.runtime, openingID: call.openingID, reason: .failed)
                        call.runtime.systemCallFailed(call.source, openingID: call.openingID)
                    }
                }
            }
        }
        guard accepted, let wake, let account else { return }
        wakeTask = Task { [weak self] in
            guard let self, let state = nativeState else { return }
            do {
                let (source, call) = try await state.hydrateNativeCall(wake, account: account)
                try await source.requireCurrent()
                guard provider === capturedProvider, uuid == identity,
                      case let .nativeWake(pending) = route, pending.account == account, pending.wake == wake,
                      state.nativeCallPushAccount(for: wake) == account, !Task.isCancelled, wake.expires > Date()
                else { return }
                let runtime = state.callRuntime
                try runtime.adoptIncomingWake(call, using: source)
                route = .native(.init(runtime: runtime, source: source, openingID: runtime.openingID,
                                     provider: provider, incoming: true))
                audio = PhoneAudioActivation(route: .native(call.media))
                deadline?.cancel(); deadline = nil
                provider.reportCall(with: identity, updated: nativeUpdate(call, source: source, incoming: true))
                runtime.observeIncomingWake(using: source)
                if pendingAction is CXAnswerCallAction { runtime.answerFromSystem(source, openingID: runtime.openingID) }
            } catch {
                if provider === capturedProvider, uuid == identity { cancelPendingNativeWake() }
            }
        }
    }

    func cancelPendingNativeWake(account: PushAccount? = nil, reason: CXCallEndedReason = .failed) {
        guard case let .nativeWake(pending) = route, account == nil || pending.account == account else { return }
        // No authoritative snapshot was admitted, so End never invents DELETE.
        wakeTask?.cancel(); wakeTask = nil
        deadline?.cancel(); deadline = nil
        pendingAction?.fail(); pendingAction = nil
        if let uuid { reportEnd(uuid, reason: reason) }
        invalidateProvider(provider) // no prepared media or lease in this state
        uuid = nil; route = nil
        ended()
    }

    func nativeCredentialsChanged(connection: AccountConnection?, token: String) {
        guard case let .nativeWake(pending) = route, let connection,
              pending.account.origin == connection.baseURL, pending.account.accountID == connection.accountID,
              !pending.account.matches(token: token) else { return }
        cancelPendingNativeWake(account: pending.account)
    }

    func start(number: String, operation: @escaping () -> Void) -> Bool {
        let capturedProviderID = ObjectIdentifier(provider)
        guard canBeginCall else { return false }
        let identity = UUID()
        uuid = identity
        route = .telephone
        audio = PhoneAudioActivation()
        outgoing = operation
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard self.map({ ObjectIdentifier($0.provider) }) == capturedProviderID, self?.uuid == identity else { return }
            self?.owner()?.dismiss()
            self?.end()
        }
        let action = CXStartCallAction(call: identity, handle: CXHandle(type: .phoneNumber, value: number))
        submit(action) { [weak self] error in
            Task { @MainActor in
                if error != nil, self.map({ ObjectIdentifier($0.provider) }) == capturedProviderID, self?.uuid == identity {
                    self?.owner()?.systemStartFailed()
                    self?.end()
                }
            }
        }
        return true
    }

    func controlIdentity(for expectedOwner: ForegroundPhone) -> ControlIdentity? {
        guard telephoneRoute, let uuid, owner() === expectedOwner else { return nil }
        return ControlIdentity(callID: uuid, ownerID: ObjectIdentifier(expectedOwner))
    }

    private func controlledCall(_ identity: ControlIdentity?) -> UUID? {
        if case let .native(call) = route {
            guard let identity, identity.callID == uuid, identity.ownerID == ObjectIdentifier(call.runtime), !call.retiring,
                  call.runtime.isCurrentSystemCall(call.source, openingID: call.openingID) else { return nil }
            return identity.callID
        }
        guard let identity, identity.callID == uuid, let currentOwner = owner(),
              identity.ownerID == ObjectIdentifier(currentOwner) else { return nil }
        return identity.callID
    }

    func requestAnswer(for identity: ControlIdentity?) {
        if let callID = controlledCall(identity) { request(CXAnswerCallAction(call: callID)) }
    }

    func requestEnd(for identity: ControlIdentity?) {
        if let callID = controlledCall(identity) { request(CXEndCallAction(call: callID)) }
    }

    var speakerEnabled: Bool { readsSpeaker() }

    func setSpeakerphone(_ enabled: Bool, for identity: ControlIdentity?) throws -> Bool {
        guard telephoneRoute, controlledCall(identity) != nil, let current = owner(),
              current.answering || current.live, audio.active else { throw PhoneEndpointError.invalidAnswer }
        try speakerOverride(enabled)
        audio.refreshRoute()
        return readsSpeaker()
    }

    func requestMute(_ muted: Bool, for identity: ControlIdentity?) {
        if let callID = controlledCall(identity) { request(CXSetMutedCallAction(call: callID, muted: muted)) }
    }

    func requestHold(_ held: Bool, for identity: ControlIdentity?) {
        guard telephoneRoute, let callID = controlledCall(identity), owner()?.holdAvailable == true else { return }
        request(CXSetHeldCallAction(call: callID, onHold: held))
    }

    private func request(_ action: CXAction) {
        let capturedProviderID = ObjectIdentifier(provider)
        let identity = uuid
        submit(action) { [weak self] error in
            Task { @MainActor in
                guard error != nil, let self, ObjectIdentifier(self.provider) == capturedProviderID, self.uuid == identity else { return }
                if case let .native(call) = self.route {
                    call.runtime.systemCallFailed(call.source, openingID: call.openingID)
                } else { self.owner()?.dismiss(); self.end() }
            }
        }
    }

    func admitted() {
        guard telephoneRoute else { return }
        // Outgoing Start waits for its own audio configuration below. This
        // callback admits only the incoming Answer after the exact server claim.
        guard let action = pendingAction as? CXAnswerCallAction else { return }
        action.fulfill()
        pendingAction = nil
    }

    func live() {
        guard telephoneRoute else { return }
        audio.feedback.end()
        deadline?.cancel()
        deadline = nil
        if let uuid, reference == nil { provider.reportOutgoingCall(with: uuid, connectedAt: Date()) }
        if let uuid {
            let update = CXCallUpdate()
            update.supportsDTMF = owner()?.keypadAvailable == true
            update.supportsHolding = true
            provider.reportCall(with: uuid, updated: update)
        }
    }

    func end() {
        guard telephoneRoute else { return }
        let previous = uuid
        let retiringProvider = provider
        heldTelephoneCall = nil
        uuid = nil
        route = nil
        reference = nil
        referenceKey = nil
        authorizingWake = false
        outgoing = nil
        pendingAction?.fail()
        pendingAction = nil
        wakeTask?.cancel()
        wakeTask = nil
        deadline?.cancel()
        deadline = nil
        audio.close()
        if let previous {
            reportEnd(previous, reason: owner()?.connectionFailed == true ? .failed : .remoteEnded)
            // Audio callbacks carry no call UUID. Retire this delegate even
            // if CallKit never sends deactivation. The endpoint holds its
            // media lease until transport teardown finishes.
            invalidateProvider(retiringProvider)
        }
        ended()
    }

    func providerDidReset(_ provider: CXProvider) {
        traceNative("provider-reset", callbackProvider: provider)
        guard provider === self.provider else { return }
        guard route != nil else { return }
        if case .nativeWake = route { cancelPendingNativeWake(); return }
        if case let .native(call) = route {
            call.runtime.endFromSystem(call.source, openingID: call.openingID)
            invalidateProvider(provider)
            call.runtime.systemAudioDeactivated(openingID: call.openingID)
        } else {
            owner()?.dismiss()
            end()
        }
    }
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        traceNative("action-timeout", callbackProvider: provider, action: action as? CXCallAction)
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        guard !action.isComplete else { return }
        action.fail()
        guard (action as? CXCallAction)?.callUUID == uuid else { return }
        // Telephone Start now remains pending during the native handoff. End
        // must not fail that exact timed-out action a second time.
        if telephoneRoute, pendingAction === action { pendingAction = nil }
        if case .nativeWake = route {
            if pendingAction === action { pendingAction = nil }
            cancelPendingNativeWake(); return
        }
        if case let .native(call) = route { call.runtime.systemCallFailed(call.source, openingID: call.openingID) }
        else { owner()?.dismiss(); end() }
    }
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        traceNative("perform-answer", callbackProvider: provider, action: action)
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        if case .nativeWake = route {
            guard action.callUUID == uuid, pendingAction == nil else { action.fail(); return }
            pendingAction = action // Apple: do not fulfill Answer before server admission.
            return
        }
        if case let .native(call) = route {
            guard action.callUUID == uuid, !call.retiring, pendingAction == nil, call.incoming,
                  call.runtime.isCurrentSystemCall(call.source, openingID: call.openingID),
                  call.runtime.call?.endpointState == .unjoined else { action.fail(); return }
            pendingAction = action
            call.runtime.answerFromSystem(call.source, openingID: call.openingID)
            return
        }
        guard action.callUUID == uuid, pendingAction == nil, owner()?.hasOwnedAttempt != true else { action.fail(); return }
        pendingAction = action
        if !authorizingWake, owner()?.call != nil { owner()?.answerCall() }
    }
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        traceNative("perform-start", callbackProvider: provider, action: action)
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        if case .nativeWake = route { action.fail(); return }
        if case let .native(call) = route {
            guard action.callUUID == uuid, !call.retiring, pendingAction == nil, !call.incoming,
                  call.runtime.isCurrentSystemCall(call.source, openingID: call.openingID),
                  call.runtime.call == nil else { action.fail(); return }
            pendingAction = action
            call.runtime.startFromSystem(call.source, openingID: call.openingID)
            return
        }
        guard action.callUUID == uuid, let outgoing, pendingAction == nil else { action.fail(); return }
        self.outgoing = nil
        outgoing()
        guard provider === self.provider, action.callUUID == uuid, !action.isComplete else { action.fail(); return }
        guard let phone = owner(), let attempt = phone.audioPreparationAttempt,
              let lease = MediaOwnership.shared.owner, lease.kind == .phone else { action.fail(); end(); return }
        let activation = audio
        pendingAction = action
        Task {
            do {
                try await MediaOwnership.shared.waitForAudioHandoff(for: lease)
                guard provider === self.provider, action.callUUID == uuid, telephoneRoute,
                      owner() === phone, phone.audioPreparationAttempt == attempt, audio === activation,
                      pendingAction === action, !action.isComplete else { throw CancellationError() }
                try activation.prepare()
                MediaOwnership.shared.audioHandoffConfigured(for: lease)
                activation.feedback.beginOutgoing()
                provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
                action.fulfill()
                pendingAction = nil
            } catch {
                guard pendingAction === action else { return }
                if !action.isComplete { action.fail() }
                pendingAction = nil
                guard provider === self.provider, action.callUUID == uuid, telephoneRoute,
                      owner() === phone, phone.audioPreparationAttempt == attempt,
                      audio === activation else { return }
                phone.systemStartFailed(); end()
            }
        }
    }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        traceNative("perform-end", callbackProvider: provider, action: action)
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        guard action.callUUID == uuid else { action.fail(); return }
        if case .nativeWake = route {
            cancelPendingNativeWake(reason: .remoteEnded)
            action.fulfill()
            return
        }
        if case let .native(call) = route {
            guard !call.retiring else { action.fail(); return }
            call.runtime.endFromSystem(call.source, openingID: call.openingID)
            action.fulfill()
            return
        }
        action.fulfill()
        owner()?.dismiss()
        end()
    }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        traceNative("perform-mute", callbackProvider: provider, action: action)
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        if case .nativeWake = route { action.fail(); return }
        if case let .native(call) = route {
            guard action.callUUID == uuid, !call.retiring else { action.fail(); return }
            Task {
                do { try await call.source.requireCurrent() }
                catch { action.fail(); return }
                guard provider === self.provider, action.callUUID == uuid, !action.isComplete,
                      nativeCall(for: call.runtime, openingID: call.openingID)?.retiring == false,
                      call.runtime.setMutedFromSystem(action.isMuted, source: call.source, openingID: call.openingID)
                else { if !action.isComplete { action.fail() }; return }
                action.fulfill()
            }
            return
        }
        guard action.callUUID == uuid, let phone = owner() else { action.fail(); return }
        Task {
            guard provider === self.provider, action.callUUID == uuid, owner() === phone else { action.fail(); return }
            let accepted = await phone.setMuted(action.isMuted)
            guard provider === self.provider, action.callUUID == uuid, owner() === phone else { action.fail(); return }
            if accepted { action.fulfill() } else { action.fail() }
        }
    }
    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        guard provider === self.provider else { if !action.isComplete { action.fail() }; return }
        guard telephoneRoute, action.callUUID == uuid, action.type == .singleTone, let phone = owner(),
              let attempt = phone.keypadAttempt else {
            action.fail(); return
        }
        Task {
            guard provider === self.provider, action.callUUID == uuid, owner() === phone, !action.isComplete,
                  await phone.sendDigits(action.digits, attemptID: attempt), provider === self.provider, action.callUUID == uuid, owner() === phone,
                  !action.isComplete else { if !action.isComplete { action.fail() }; return }
            action.fulfill()
        }
    }
    func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        guard provider === self.provider, telephoneRoute, action.callUUID == uuid,
              let phone = owner(), phone.holdAvailable else { action.fail(); return }
        Task {
            guard provider === self.provider, action.callUUID == uuid, owner() === phone, !action.isComplete else {
                if !action.isComplete { action.fail() }; return
            }
            let accepted = await phone.setHeld(action.isOnHold)
            guard provider === self.provider, action.callUUID == uuid, owner() === phone, !action.isComplete else {
                if !action.isComplete { action.fail() }; return
            }
            guard accepted else { action.fail(); return }
            do {
                if !action.isOnHold { try audio.prepare() }
                heldTelephoneCall = action.isOnHold ? uuid : nil
                action.fulfill()
            } catch { action.fail(); phone.dismiss(); end() }
        }
    }
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        traceNative("did-activate", callbackProvider: provider)
        guard provider === self.provider else { return }
        if case .nativeWake = route { return } // No prepared/admitted media or fulfilled Answer.
        if case let .native(call) = route {
            guard audio.awaitsDeactivation else { return }
            let activation = audio
            activation.observeNativeActivation()
            guard !call.retiring else { return }
            Task {
                do { try await call.source.requireCurrent() }
                catch { call.runtime.endFromSystem(call.source, openingID: call.openingID); return }
                guard provider === self.provider, self.audio === activation,
                      nativeCall(for: call.runtime, openingID: call.openingID)?.retiring == false,
                      call.runtime.isCurrentSystemCall(call.source, openingID: call.openingID),
                      call.runtime.ownsSystemMediaLease,
                      AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
                activation.enableNativeAudio()
                self.traceNative("native-audio-enabled", callbackProvider: provider)
            }
            return
        }
        if uuid != nil, heldTelephoneCall != uuid, !audio.active {
            audio.activate()
            owner()?.updateSystemAudio(audio)
        }
    }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        traceNative("did-deactivate", callbackProvider: provider)
        guard provider === self.provider else { return }
        if case .nativeWake = route { return }
        if case let .native(call) = route {
            guard audio.awaitsDeactivation else { return }
            audio.deactivate()
            call.runtime.endFromSystem(call.source, openingID: call.openingID)
            call.runtime.systemAudioDeactivated(openingID: call.openingID)
            return
        }
        guard uuid != nil, audio.active else { return }
        if let phone = owner(), phone.establishedEndpointAttempt != nil {
            audio.suspendTelephoneAudio()
            phone.updateSystemAudio(audio)
            return
        }
        audio.deactivate()
        owner()?.dismiss()
        end()
    }
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        let token = pushCredentials.token
        Task { await tokenChanged(token) }
        Task { await nativeState?.nativeCallPushTokenChanged(token) }
    }
    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        if type == .voIP {
            Task { await tokenChanged(nil) }
            Task { await nativeState?.nativeCallPushTokenChanged(nil) }
        }
    }

    @available(iOS 26.4, *)
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload,
                      metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping @Sendable () -> Void) {
        receive(payload.dictionaryPayload, mustReport: metadata.mustReport, completion: completion)
    }
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping @Sendable () -> Void) {
        guard type == .voIP else { completion(); return }
        receive(payload.dictionaryPayload, mustReport: true, completion: completion)
    }
}
