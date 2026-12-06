import AVFoundation
import Combine
import Foundation
import Observation
import CFNetwork


struct PhoneNumberMetadata: Equatable, Sendable {
    let numberType: String?
    let regionCode: String?
    let numberingArea: String?
    let originalCarrier: String?

    init(e164: String?) {
        var result = BasstokPhoneNumberMetadata()
        guard let e164, e164.withCString({ basstok_phone_number_metadata($0, e164.utf8.count, &result) }) else {
            numberType = nil; regionCode = nil; numberingArea = nil; originalCarrier = nil
            return
        }
        numberType = Self.typeName(result.type)
        regionCode = Self.text(&result.region)
        numberingArea = Self.text(&result.area)
        originalCarrier = Self.text(&result.original_carrier)
    }

    var countryName: String? {
        regionCode.flatMap { AppLocalization.locale.localizedString(forRegionCode: $0) }
    }
    var numberingPlan: String? { countryName.map { localized("{0} numbering plan", $0) } }
    var areaLabel: String? { numberingArea.map { localized("Numbering area: {0}", $0) } }
    var carrierLabel: String? { originalCarrier.map { localized("Original carrier: {0}", $0) } }
    var summary: String? {
        let plan = numberingArea == nil && originalCarrier == nil ? numberingPlan : nil
        let parts = [numberType, areaLabel ?? plan, carrierLabel].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    static var allocationExplanation: String {
        localized("Numbering information describes the number’s allocation, not the person’s location. The original carrier may differ from the current provider.")
    }

    private static func text<T>(_ value: inout T) -> String? {
        withUnsafeBytes(of: &value) { bytes in
            guard let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
            return String(bytes: bytes.prefix(end), encoding: .utf8)
        }
    }

    private static func typeName(_ type: BasstokPhoneNumberType) -> String? {
        switch type {
        case BASSTOK_PHONE_NUMBER_FIXED_LINE: return "Landline"
        case BASSTOK_PHONE_NUMBER_MOBILE: return "Mobile"
        case BASSTOK_PHONE_NUMBER_FIXED_OR_MOBILE: return "Landline or mobile"
        case BASSTOK_PHONE_NUMBER_TOLL_FREE: return "Toll-free"
        case BASSTOK_PHONE_NUMBER_PREMIUM_RATE: return "Premium rate"
        case BASSTOK_PHONE_NUMBER_SHARED_COST: return "Shared cost"
        case BASSTOK_PHONE_NUMBER_VOIP: return "VoIP"
        case BASSTOK_PHONE_NUMBER_PERSONAL: return "Personal number"
        case BASSTOK_PHONE_NUMBER_PAGER: return "Pager"
        case BASSTOK_PHONE_NUMBER_UNIVERSAL_ACCESS: return "Universal access"
        case BASSTOK_PHONE_NUMBER_VOICEMAIL: return "Voicemail"
        default: return nil
        }
    }
}

extension PhoneDialNumber {
    var metadata: PhoneNumberMetadata { .init(e164: e164) }
    var numberType: String? { metadata.numberType }
}

func isTemporaryPhoneReadFailure(_ error: any Error) -> Bool {
    if let failure = error as? URLError {
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(failure.code)
    }
    if let failure = error as? BasstokAPIError {
        return [408, 429, 500, 502, 503, 504].contains(failure.status)
    }
    return false
}


@MainActor
private final class PhoneRegistrarResolver {
    private var host: CFHost?
    private var continuation: CheckedContinuation<String, Error>?
    private var deadline: Task<Void, Never>?

    static func resolve(_ registrar: String) async throws -> String {
        guard registrar.hasPrefix("sips:"), registrar.utf8.count <= 512,
              let components = URLComponents(string: "https://" + registrar.dropFirst(5)),
              let hostname = components.host, !hostname.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil
        else { throw PhoneEndpointError.invalidAnswer }
        let resolver = PhoneRegistrarResolver()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                resolver.continuation = continuation
                let host = CFHostCreateWithName(nil, hostname as CFString).takeRetainedValue()
                resolver.host = host
                var context = CFHostClientContext(version: 0,
                    info: Unmanaged.passUnretained(resolver).toOpaque(), retain: nil, release: nil,
                    copyDescription: nil)
                let installed = CFHostSetClient(host, { _, _, error, info in
                    guard let info else { return }
                    MainActor.assumeIsolated {
                        let resolver = Unmanaged<PhoneRegistrarResolver>.fromOpaque(info).takeUnretainedValue()
                        guard (error?.pointee.error ?? 0) == 0, let host = resolver.host,
                              let addresses = CFHostGetAddressing(host, nil)?.takeUnretainedValue() as? [Data],
                              addresses.count <= 32 else {
                            resolver.finish(.failure(PhoneEndpointError.invalidAnswer)); return
                        }
                        for data in addresses {
                            let address: String? = data.withUnsafeBytes { bytes in
                                guard let base = bytes.baseAddress, bytes.count >= MemoryLayout<sockaddr>.size else { return nil }
                                var output = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                                guard getnameinfo(base.assumingMemoryBound(to: sockaddr.self), socklen_t(bytes.count),
                                    &output, socklen_t(output.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                                return String(cString: output)
                            }
                            if let address { resolver.finish(.success(address)); return }
                        }
                        resolver.finish(.failure(PhoneEndpointError.invalidAnswer))
                    }
                }, &context)
                guard installed else { resolver.finish(.failure(PhoneEndpointError.invalidAnswer)); return }
                CFHostScheduleWithRunLoop(host, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
                var error = CFStreamError()
                guard CFHostStartInfoResolution(host, .addresses, &error) else {
                    resolver.finish(.failure(PhoneEndpointError.invalidAnswer)); return
                }
                resolver.deadline = Task {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    resolver.finish(.failure(PhoneEndpointError.invalidAnswer))
                }
            }
        } onCancel: {
            Task { @MainActor in resolver.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        if let host {
            CFHostCancelInfoResolution(host, .addresses)
            CFHostSetClient(host, nil, nil)
            CFHostUnscheduleFromRunLoop(host, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        host = nil
        continuation.resume(with: result)
    }
}

@MainActor
protocol ForegroundPhoneEndpoint: AnyObject {
    func connect(claimAnswer: @escaping @MainActor () async throws -> PhoneCallAnswer) async throws
    func setAudioActive(_ active: Bool) async throws
    func mute(_ muted: Bool) async throws
    func hold(_ held: Bool) async throws
    func sendDigits(_ digits: String) async throws
    func hangup() async throws
}

extension ForegroundPhoneEndpoint {
    func hold(_ held: Bool) async throws { throw PhoneEndpointError.invalidAnswer }
}

extension PhoneEndpoint: ForegroundPhoneEndpoint {
    func connect(claimAnswer: @escaping @MainActor () async throws -> PhoneCallAnswer) async throws {
        try await connect(resolvedPeerAddress: nil, claimAnswer: claimAnswer)
    }
}

enum PhoneDialSource: Equatable, Sendable {
    case managed
    case privateLine(lineID: String, connectionID: String)
    case sharedLine(lineID: String, connectionID: String)
    case preview(PhoneCallPreview)

    var sharedLineID: String? {
        if case let .preview(value) = self { return value.route.sharedLineID }
        if case let .sharedLine(lineID, _) = self { return lineID }
        return nil
    }
    var lineID: String? {
        if case let .preview(value) = self { return value.route.lineID }
        if case let .privateLine(lineID, _) = self { return lineID }
        return nil
    }
}

@MainActor
@Observable
final class ForegroundPhone {
    private enum FailurePresentation { case none, connection, guidance }
    struct OutgoingDial: Equatable {
        let source: PhoneDialSource
        let number: String
        var recipient: KeypadRecipient? = nil
    }
    private(set) var call: PhoneCall?
    private(set) var answering = false
    private(set) var muted = false
    private(set) var held = false
    private(set) var holding = false
    var holdAvailable: Bool { liveAttempt != nil && endpoint != nil && !holding }
    private(set) var keypadAvailable = false
    var liveAttempt: UUID? { live && !closed && !retiring ? attempt : nil }
    var establishedEndpointAttempt: UUID? { endpointLive && !closed && !retiring ? attempt : nil }
    var keypadAttempt: UUID? { keypadAvailable && !held && !holding ? liveAttempt : nil }
    var muteAvailable: Bool { !closed && !retiring && attempt != nil && endpoint != nil }
    var audioPreparationAttempt: UUID? { !closed && !retiring && endpoint != nil ? attempt : nil }
    private(set) var live = false
    private(set) var connectedAt: Date?
    private(set) var message: String?
    private var failurePresentation = FailurePresentation.none
    var connectionFailed: Bool { failurePresentation != .none }
    var failureGuidance: String? { failurePresentation == .guidance ? message : nil }
    private(set) var closed = false
    private(set) var cleanupFailed = false
    private(set) var outgoingNumber: String?
    private(set) var outgoingSharedLineID: String?
    private(set) var outgoingLineID: String?
    private(set) var lastDial: OutgoingDial?
    // Only the first visible instant belongs to the existing outgoing
    // presentation lifetime. The view owns its single cancellable dwell task;
    // minimizing/reopening never creates an attempt or resets this clock.
    private(set) var attemptFirstShownAt: ContinuousClock.Instant?
    func resetAttemptPresentation() { attemptFirstShownAt = nil }
    func markAttemptPresented() -> ContinuousClock.Instant {
        if let attemptFirstShownAt { return attemptFirstShownAt }
        let shown = ContinuousClock.now
        attemptFirstShownAt = shown
        return shown
    }
    private var endedNumber: String?
    var failedNumber: String? { message == nil && !cleanupFailed ? nil : lastDial?.number ?? endedNumber }
    var canRetry: Bool { canDial && message != nil && lastDial != nil && !allowanceExhausted && !callerIDUnavailable }
    private var previewIdentity: PhoneOutgoingIdentity?
    var outgoingIdentity: PhoneOutgoingIdentity? {
        call?.direction == .incoming ? nil : call?.outgoingIdentity ?? previewIdentity
    }
    private(set) var allowanceExhausted = false
    private(set) var callerIDUnavailable = false
    var rejectedPersonalCallerID: Bool {
        guard callerIDUnavailable, case let .preview(preview)? = lastDial?.source else { return false }
        return preview.callerIDChoice == .verifiedPersonal
    }
    var canDial: Bool { !closed && call == nil && !hasOwnedAttempt }
    var hasOwnedAttempt: Bool { retiring || endpoint != nil }
    private var ignored: Set<String> = []
    private var endpoint: (any ForegroundPhoneEndpoint)?
    private var observation: AnyCancellable?
    private var attempt: UUID?
    private var winner = false
    private var endpointLive = false
    private var retiring = false
    private var dirty = false
    private var publicationRevision: UInt64 = 0
    private(set) var reconciliation: Task<Void, Never>?
    private(set) var cleanup: Task<Void, Never>?
    private(set) var expiry: Task<Void, Never>?
    private var expiryDate: Date?
    private var retiringCallID: String?
    private var answeringTask: Task<Void, Never>?
    private let list: @MainActor () async throws -> [PhoneCall]
    private let answer: @MainActor (String, UUID) async throws -> PhoneCallAnswer
    private let dial: @MainActor (PhoneDialSource, String, UUID) async throws -> PhoneCallAnswer
    private let leave: @MainActor (String) async -> PhoneCall?
    private let makeEndpoint: @MainActor () -> any ForegroundPhoneEndpoint
    private let expiryLimit: TimeInterval
    private let retired: @MainActor () -> Void
    private let incoming: @MainActor (PhoneCall) -> Void
    private let mayPresent: @MainActor (PhoneCall) -> Bool
    private let admitted: @MainActor () -> Void
    private let connected: @MainActor () -> Void
    private let ended: @MainActor () -> Void

    init(list: @escaping @MainActor () async throws -> [PhoneCall],
         answer: @escaping @MainActor (String, UUID) async throws -> PhoneCallAnswer,
         leave: @escaping @MainActor (String) async -> PhoneCall?,
         dial: @escaping @MainActor (PhoneDialSource, String, UUID) async throws -> PhoneCallAnswer,
         makeEndpoint: @escaping @MainActor () -> any ForegroundPhoneEndpoint = { PhoneEndpoint() },
         expiryLimit: TimeInterval = 90,
         retired: @escaping @MainActor () -> Void = {},
         incoming: @escaping @MainActor (PhoneCall) -> Void = { _ in },
         mayPresent: @escaping @MainActor (PhoneCall) -> Bool = { _ in true },
         admitted: @escaping @MainActor () -> Void = {},
         connected: @escaping @MainActor () -> Void = {},
         ended: @escaping @MainActor () -> Void = {}) {
        self.list = list
        self.answer = answer
        self.dial = dial
        self.leave = leave
        self.makeEndpoint = makeEndpoint
        self.expiryLimit = min(90, max(0, expiryLimit))
        self.retired = retired
        self.incoming = incoming
        self.mayPresent = mayPresent
        self.admitted = admitted
        self.connected = connected
        self.ended = ended
    }

    func admitIncoming(_ candidate: PhoneCall) -> Bool {
        guard !closed, !retiring, candidate.direction == .incoming, candidate.status == .ringing,
              !ignored.contains(candidate.id) else { return false }
        if let call { return call.id == candidate.id && call.owner == candidate.owner }
        guard attempt == nil else { return false }
        call = candidate
        failurePresentation = .none
        callerIDUnavailable = false
        lastDial = nil
        endedNumber = nil
        message = nil
        scheduleExpiry()
        guard call != nil else { return false }
        incoming(candidate)
        return true
    }

    func signal() {
        guard !closed else { return }
        dirty = true
        guard reconciliation == nil else { return }
        reconciliation = Task {
            defer { reconciliation = nil }
            while dirty && !closed {
                dirty = false
                let revision = publicationRevision
                do {
                    let calls = try await list()
                    guard !closed, !Task.isCancelled else { return }
                    if dirty { continue }
                    if revision != publicationRevision { dirty = true; continue }
                    guard calls.count <= 16, Set(calls.map(\.id)).count == calls.count else {
                        close(); return
                    }
                    ignored.formIntersection(Set(calls.map(\.id)))
                    if let current = call {
                        guard let updated = calls.first(where: { $0.id == current.id }) else {
                            message = localized("This call was answered elsewhere or has ended.")
                            dismiss(); continue
                        }
                        guard updated.owner == current.owner, updated.direction == current.direction else {
                            close(); return
                        }
                        if updated.status == .ended {
                            message = localized("This call was answered elsewhere or has ended.")
                            showFailure(updated)
                            dismiss(); continue
                        }
                        if updated.status != .ringing && attempt == nil {
                            message = localized("This call was answered elsewhere or has ended.")
                            dismiss(); continue
                        }
                        call = updated
                        reconcileConnection()
                    } else if !retiring && attempt == nil {
                        if let candidate = calls.first(where: { $0.direction == .incoming && $0.status == .ringing && !ignored.contains($0.id) && mayPresent($0) }) {
                            _ = admitIncoming(candidate)
                        }
                    }
                    scheduleExpiry()
                } catch is CancellationError {
                    if Task.isCancelled { return }
                } catch let error as URLError where error.code == .cancelled {
                    if Task.isCancelled { return }
                } catch is APIAuthorizationContextError {
                    close()
                } catch let error as BasstokAPIError where [401, 403, 404].contains(error.status) {
                    close()
                } catch {
                    if !closed && !isTemporaryPhoneReadFailure(error) { dismiss() }
                }
            }
        }
    }

    func answerCall() {
        guard !closed, !retiring, attempt == nil, let call, call.direction == .incoming else { return }
        startAttempt(direction: .incoming) { identity in
            let result = try await self.answer(call.id, identity)
            guard result.call.id == call.id, result.call.owner == call.owner else { throw PhoneEndpointError.invalidAnswer }
            return result
        }
    }

    func dialCall(source: PhoneDialSource, number: String) {
        guard canDial, PhoneCall.validNumber(number) else { return }
        rememberOutgoing(source: source, number: number)
        allowanceExhausted = false
        failurePresentation = .none
        outgoingNumber = number
        outgoingSharedLineID = source.sharedLineID
        outgoingLineID = source.lineID
        if case let .preview(value) = source { previewIdentity = value.outgoingIdentity }
        else { previewIdentity = nil }
        startAttempt(direction: .outgoing) { identity in
            let result = try await self.dial(source, number, identity)
            let matchesOwner: Bool
            switch (source, result.call.owner) {
            case (.managed, .personal): matchesOwner = result.call.lineID == nil
            case (.privateLine(let expected, _), .personal): matchesOwner = result.call.lineID == expected
            case (.sharedLine(let expected, _), .shared(let actual)): matchesOwner = expected == actual && result.call.lineID == nil
            case (.preview(let preview), .personal):
                matchesOwner = preview.route.sharedLineID == nil && result.call.lineID == preview.route.lineID &&
                    result.call.outgoingIdentity == preview.outgoingIdentity
            case (.preview(let preview), .shared(let actual)):
                matchesOwner = preview.route.sharedLineID == actual && result.call.lineID == nil && result.call.outgoingIdentity == preview.outgoingIdentity
            default: matchesOwner = false
            }
            guard matchesOwner, result.call.remoteAddress == number else {
                throw PhoneEndpointError.invalidAnswer
            }
            return result
        }
    }

    func rememberOutgoing(source: PhoneDialSource, number: String, recipient: KeypadRecipient? = nil) {
        guard canDial, PhoneCall.validNumber(number) else { return }
        lastDial = OutgoingDial(source: source, number: number,
            recipient: recipient ?? (lastDial?.number == number ? lastDial?.recipient : nil))
        endedNumber = nil
        outgoingNumber = number
        message = nil
        failurePresentation = .none
        allowanceExhausted = false
        callerIDUnavailable = false
        if case let .preview(preview) = source { previewIdentity = preview.outgoingIdentity }
        else { previewIdentity = nil }
    }

    func retryFailed(_ error: any Error) {
        guard canRetry else { return }
        failEndpoint(error, direction: .outgoing)
    }

    func systemStartFailed() {
        outgoingNumber = nil
        previewIdentity = nil
        failurePresentation = .connection
        message = localized("Couldn’t start this call. Try again.")
        dismiss()
    }

    private func startAttempt(direction: PhoneCall.Direction,
                              claim: @escaping @MainActor (UUID) async throws -> PhoneCallAnswer) {
        let identity = UUID()
        attempt = identity
        publicationRevision &+= 1
        answering = true
        endpointLive = false
        message = nil
        let endpoint = makeEndpoint()
        self.endpoint = endpoint
        if let native = endpoint as? PhoneEndpoint {
            // Reserve the existing endpoint lease synchronously, before the
            // outgoing CallKit callback prepares the shared audio session.
            do { try native.prepareMedia() }
            catch { failEndpoint(error, direction: direction); return }
            observation = Publishers.CombineLatest(native.$event, native.$failure).sink { [weak self] event, failure in
                self?.receiveEndpointEvent(event, failure: failure, attemptID: identity, direction: direction)
            }
        }
        answeringTask = Task {
            do {
                try await endpoint.connect { [self] in
                    guard !closed, !retiring, attempt == identity else { throw CancellationError() }
                    let result = try await claim(identity)
                    guard result.call.direction == direction else { throw PhoneEndpointError.invalidAnswer }
                    winner = true
                    retiringCallID = result.call.id
                    guard !closed, !retiring, attempt == identity else { throw CancellationError() }
                    if direction == .outgoing {
                        call = result.call
                        publicationRevision &+= 1
                        scheduleExpiry()
                        signal()
                    }
                    admitted()
                    return result
                }
            } catch {
                if !closed && !retiring {
                    failEndpoint(error, direction: direction)
                }
            }
        }
    }


    func receiveEndpointEvent(_ event: PhoneEndpointEvent?, failure: (any Error)?,
                              attemptID: UUID, direction: PhoneCall.Direction) {
        guard attempt == attemptID, !retiring, !closed else { return }
        if let failure = event?.terminalFailure ?? failure {
            failEndpoint(failure, direction: direction)
            return
        }
        if event?.state == .live {
            keypadAvailable = event?.keypadAvailable == true
            endpointLive = true
            reconcileConnection()
        }
        if let event, event.state == .ended {
            if live && ![.owner, .remote, .none].contains(event.reason) {
                failurePresentation = .connection
                message = localized("Call Failed")
            } else if direction == .outgoing && !live {
                // An unanswered or
                // remotely ended call is an ordinary end, not a dial failure.
                switch event.reason {
                case .owner, .remote, .timeout:
                    message = localized("Call Ended")
                default:
                    failurePresentation = .connection
                    message = localized("Couldn’t connect this call. Try again.")
                }
            }
            dismiss()
        }
    }

    private func reconcileConnection() {
        guard !live, !retiring, winner, endpointLive, let call,
              !call.owner.isPersonal || call.status == .live else { return }
        live = true
        connectedAt = Date()
        answering = false
        expiry?.cancel()
        expiry = nil
        connected()
    }

    func updateSystemAudio(_ activation: PhoneAudioActivation) {
        guard let attempt = establishedEndpointAttempt, let endpoint else { return }
        let active = activation.active
        Task {
            guard establishedEndpointAttempt == attempt, activation.active == active else { return }
            do { try await endpoint.setAudioActive(active) }
            catch {
                guard establishedEndpointAttempt == attempt, activation.active == active else { return }
                failurePresentation = .connection
                message = localized("Call Failed")
                dismiss()
            }
        }
    }

    private func failEndpoint(_ failure: (any Error)?, direction: PhoneCall.Direction) {
        failurePresentation = .guidance
        if let failure = failure as? BasstokAPIError {
            if failure.status == 402 && failure.code == "allowance_exhausted" {
                allowanceExhausted = true
                message = localized("Your calling allowance is used up.")
            } else if failure.isSessionExpired {
                message = localized("Recover your account to make calls.")
            } else if failure.status == 403 && failure.code == "member_admission_required" {
                message = localized("Verify your number to make calls.")
            } else if failure.isManagedCallDestinationNotIncluded {
                message = localized("This number isn’t included")
            } else if failure.isCallerIDUnavailable {
                callerIDUnavailable = true
                message = localized("The selected caller ID is unavailable for this destination.")
            } else if failure.code == "call_preview_changed" {
                message = localized("Your outgoing number or calling terms changed. Review them before calling again.")
            } else if failure.status == 409 || failure.status >= 500 {
                failurePresentation = .connection
                message = localized("Calling is temporarily unavailable. Try again shortly.")
            } else {
                failurePresentation = .connection
                message = localized("Couldn’t start this call. Try again.")
            }
        } else if failure as? PhoneEndpointError == .secureAudio {
            message = localized("Your calling account could not establish secure audio. Check its security settings.")
        } else {
            failurePresentation = .connection
            message = direction == .incoming
                ? localized("Couldn’t connect this call. Try again when another call arrives.")
                : localized("Couldn’t connect this call. Try again.")
        }
        dismiss()
    }

    func toggleMute() async {
        _ = await setMuted(!muted)
    }

    func sendDigits(_ digits: String, attemptID identity: UUID) async -> Bool {
        guard keypadAttempt == identity, let endpoint,
              !Task.isCancelled, !digits.isEmpty, digits.utf8.count <= 16,
              digits.utf8.allSatisfy({ (48...57).contains($0) || $0 == 42 || $0 == 35 }) else { return false }
        do {
            try await endpoint.sendDigits(digits)
            return !closed && !retiring && live && attempt == identity && !Task.isCancelled
        } catch { return false }
    }


    func setMuted(_ value: Bool) async -> Bool {
        guard !closed, !retiring, let identity = attempt, let endpoint else { return false }
        do {
            try await endpoint.mute(value)
            guard !closed, !retiring, attempt == identity else { return false }
            muted = value
            return true
        } catch {
            guard !closed, !retiring, attempt == identity else { return false }
            failurePresentation = .guidance
            message = localized("Couldn’t change the microphone. The call has ended.")
            dismiss()
            return false
        }
    }

    // The SIP answer, rather than a mute
    // toggle or accepted command, completes Hold/Resume for this exact attempt.
    func setHeld(_ value: Bool) async -> Bool {
        guard holdAvailable, let identity = attempt, let endpoint else { return false }
        if held == value { return true }
        holding = true
        defer { if attempt == identity { holding = false } }
        do {
            try await endpoint.hold(value)
            guard !closed, !retiring, attempt == identity else { return false }
            held = value
            return true
        } catch {
            guard !closed, !retiring, attempt == identity else { return false }
            failurePresentation = .guidance
            message = localized("Couldn’t change hold. The call has ended.")
            dismiss()
            return false
        }
    }

    func close() {
        closed = true
        message = nil
        lastDial = nil
        attemptFirstShownAt = nil
        endedNumber = nil
        reconciliation?.cancel()
        dismiss()
    }

    func clearMessage() { message = nil; failurePresentation = .none; allowanceExhausted = false; callerIDUnavailable = false; lastDial = nil; attemptFirstShownAt = nil; endedNumber = nil }

    private func showFailure(_ ended: PhoneCall) {
        guard !closed, ended.status == .ended, ended.direction == .outgoing else { return }
        switch ended.endedReason {
        case .disconnected, .timeout, .unavailable:
            guard live else { return }
            failurePresentation = .connection
            message = localized("Call Failed")
        case .insufficientCredit:
            failurePresentation = .guidance
            allowanceExhausted = true
            message = localized("Not enough calling credit. Check your plan in Settings.")
        case .destinationUnavailable:
            failurePresentation = .guidance
            message = localized("Calling isn’t available for this number.")
        default: break
        }
    }

    private func scheduleExpiry() {
        guard let call, !live else { return }
        let formatter = ISO8601DateFormatter()
        let parsed = formatter.date(from: call.expiresAt)
        formatter.formatOptions.insert(.withFractionalSeconds)
        guard let parsed = parsed ?? formatter.date(from: call.expiresAt) else { dismiss(); return }
        let maximum = call.owner.isPersonal ? 90.0 : 45.0
        let deadline = min(expiryDate ?? Date().addingTimeInterval(min(expiryLimit, maximum)), parsed)
        guard deadline > Date() else { dismiss(); return }
        guard expiryDate != deadline else { return }
        expiryDate = deadline
        expiry?.cancel()
        expiry = Task {
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard !closed, !live, self.call?.id == call.id else { return }
            message = localized("This call was answered elsewhere or has ended.")
            dismiss()
        }
    }

    func dismiss() {
        guard !retiring, call != nil || attempt != nil || outgoingNumber != nil else { return }
        if let current = call { ignored.insert(current.id) }
        endedNumber = outgoingNumber ?? call?.remoteAddress
        call = nil
        outgoingNumber = nil
        previewIdentity = nil
        outgoingSharedLineID = nil
        outgoingLineID = nil
        retiring = true
        keypadAvailable = false
        ended()
        expiry?.cancel()
        expiry = nil
        expiryDate = nil
        observation = nil
        retryCleanup()
    }

    func retryCleanup() {
        guard retiring, cleanup == nil else { return }
        cleanupFailed = false
        let endpoint = endpoint
        let pending = answeringTask
        cleanup = Task {
            do {
                try await endpoint?.hangup()
                await pending?.value
                if winner, let callID = retiringCallID,
                   let ended = await leave(callID), ended.id == callID { showFailure(ended) }
                self.endpoint = nil
                answeringTask = nil
                attempt = nil
                winner = false
                answering = false
                live = false
                connectedAt = nil
                endpointLive = false
                muted = false
                held = false
                holding = false
                retiring = false
                retiringCallID = nil
                cleanup = nil
                retired()
            } catch {
                closed = true
                cleanupFailed = true
                cleanup = nil
            }
        }
    }
}


struct PhoneEndpointEvent: Sendable, Equatable {
    enum State: Sendable, Equatable { case connecting, registered, ringing, answering, live, ended }
    enum Reason: Sendable, Equatable {
        case none, owner, remote, timeout, transport, protocolFailure, authentication, audio, media

        init(nativeValue: UInt32) {
            switch phone_endpoint_reason(rawValue: nativeValue) {
            case PHONE_ENDPOINT_NONE: self = .none
            case PHONE_ENDPOINT_OWNER: self = .owner
            case PHONE_ENDPOINT_REMOTE: self = .remote
            case PHONE_ENDPOINT_TIMEOUT: self = .timeout
            case PHONE_ENDPOINT_TRANSPORT: self = .transport
            case PHONE_ENDPOINT_AUTHENTICATION: self = .authentication
            case PHONE_ENDPOINT_AUDIO: self = .audio
            case PHONE_ENDPOINT_MEDIA: self = .media
            default: self = .protocolFailure
            }
        }
    }
    let state: State
    let reason: Reason
    let error: Int32
    let muted: Bool
    let keypadAvailable: Bool
    let mediaStarting: Bool
    let held: Bool
    let holdPending: Bool

    init(state: State, reason: Reason, error: Int32, muted: Bool, keypadAvailable: Bool = false,
         mediaStarting: Bool = false, held: Bool = false, holdPending: Bool = false) {
        self.state = state
        self.reason = reason
        self.error = error
        self.muted = muted
        self.keypadAvailable = keypadAvailable
        self.mediaStarting = mediaStarting
        self.held = held
        self.holdPending = holdPending
    }
    var terminalFailure: PhoneEndpointError? { state == .ended && reason == .media ? .secureAudio : nil }
}

extension PhoneEndpointEvent {
    fileprivate init(_ event: phone_endpoint_event) {
        switch event.state {
        case PHONE_ENDPOINT_CONNECTING: state = .connecting
        case PHONE_ENDPOINT_REGISTERED: state = .registered
        case PHONE_ENDPOINT_RINGING: state = .ringing
        case PHONE_ENDPOINT_ANSWERING: state = .answering
        case PHONE_ENDPOINT_LIVE: state = .live
        default: state = .ended
        }
        reason = Reason(nativeValue: event.reason.rawValue)
        error = event.error
        muted = event.muted
        keypadAvailable = event.keypad_available
        mediaStarting = event.media_starting
        held = event.held
        holdPending = event.hold_pending
    }
}

enum PhoneEndpointError: Error, Equatable {
    case secureAudio
    case invalidAnswer
    case alreadyStarted
    case native(Int32)
}

private final class PhoneEndpointEvents: Sendable {
    let receive: @Sendable (PhoneEndpointEvent) -> Void
    init(_ receive: @escaping @Sendable (PhoneEndpointEvent) -> Void) { self.receive = receive }
}

private struct PhoneEndpointStorage: @unchecked Sendable {
    var endpoint: OpaquePointer?
    var events: UnsafeMutableRawPointer?

    mutating func destroy() throws {
        if endpoint != nil {
            let result = phone_endpoint_destroy(&endpoint)
            guard result == 0 else { throw PhoneEndpointError.native(result) }
        }
        if let events { Unmanaged<PhoneEndpointEvents>.fromOpaque(events).release() }
        events = nil
    }
}

extension PhoneCallAnswer.EndpointRole {
    var endpointDirection: phone_endpoint_direction {
        switch self {
        case .callee: PHONE_ENDPOINT_INCOMING
        case .caller: PHONE_ENDPOINT_OUTGOING
        }
    }
}

private actor PhoneEndpointTransport {
    private var storage = PhoneEndpointStorage()
    private var pendingMuted = false
    private var closed = false

    func start(_ answer: PhoneCallAnswer, peer: String,
               receive: @escaping @Sendable (PhoneEndpointEvent) -> Void) throws {
        guard !closed, storage.endpoint == nil else { throw PhoneEndpointError.alreadyStarted }
        guard let timeout = answer.setupTimeoutMilliseconds() else { throw PhoneEndpointError.invalidAnswer }
        let events = Unmanaged.passRetained(PhoneEndpointEvents(receive)).toOpaque()
        storage.events = events
        let result = answer.call.id.withCString { identity in
            answer.registrarURI.withCString { registrar in
                answer.answerToken.withCString { token in
                    answer.tlsCertificatePEM.withCString { certificate in
                        peer.withCString { address in
                            var configuration = phone_endpoint_config(call_id: identity,
                                registrar_uri: registrar, answer_token: token,
                                tls_certificate_pem: certificate, resolved_peer_address: address,
                                audio: PHONE_ENDPOINT_PLATFORM_AUDIO,
                                direction: answer.endpointRole.endpointDirection,
                                setup_timeout_ms: timeout,
                                live_timeout_ms: 14_400_000, initial_muted: pendingMuted)
                            return phone_endpoint_create(&storage.endpoint, &configuration, { event, argument in
                                guard let event, let argument else { return }
                                Unmanaged<PhoneEndpointEvents>.fromOpaque(argument).takeUnretainedValue()
                                    .receive(PhoneEndpointEvent(event.pointee))
                            }, events)
                        }
                    }
                }
            }
        }
        if result != 0 {
            try storage.destroy()
            throw PhoneEndpointError.native(result)
        }
    }

    func answer() throws {
        guard let endpoint = storage.endpoint else { throw PhoneEndpointError.invalidAnswer }
        let result = phone_endpoint_answer(endpoint)
        guard result == 0 else { throw PhoneEndpointError.native(result) }
    }

    func setAudioActive(_ active: Bool) throws {
        guard !closed, let endpoint = storage.endpoint else { throw PhoneEndpointError.invalidAnswer }
        let result = phone_endpoint_set_audio_active(endpoint, active)
        guard result == 0 else { throw PhoneEndpointError.native(result) }
    }

    func mute(_ muted: Bool) throws {
        guard !closed else { throw PhoneEndpointError.invalidAnswer }
        pendingMuted = muted
        guard let endpoint = storage.endpoint else { return }
        let result = phone_endpoint_mute(endpoint, muted)
        guard result == 0 else { throw PhoneEndpointError.native(result) }
    }

    func hold(_ held: Bool) throws {
        guard !closed, let endpoint = storage.endpoint else { throw PhoneEndpointError.invalidAnswer }
        let result = phone_endpoint_hold(endpoint, held)
        guard result == 0 else { throw PhoneEndpointError.native(result) }
    }

    func sendDigits(_ digits: String) throws {
        guard let endpoint = storage.endpoint else { throw PhoneEndpointError.invalidAnswer }
        let result = digits.withCString { phone_endpoint_digits(endpoint, $0) }
        guard result == 0 else { throw PhoneEndpointError.native(result) }
    }

    func stop() throws {
        closed = true
        if let endpoint = storage.endpoint { _ = phone_endpoint_hangup(endpoint) }
        try storage.destroy()
    }

    deinit { try? storage.destroy() }
}

@MainActor
final class PhoneEndpoint: ObservableObject {
    @Published private(set) var event: PhoneEndpointEvent?
    @Published private(set) var failure: (any Error)?
    @Published private(set) var isStopped = false
    private let ownership: MediaOwnership
    private let transport = PhoneEndpointTransport()
    private var lease: MediaOwnership.Lease?
    private let audio: PhoneAudioActivation
    private let permission: @MainActor () async -> Bool
    private var starting: Task<Void, Error>?
    private var stopping: Task<Void, Error>?
    private var started = false
    private var closed = false
    private var endpointRole: PhoneCallAnswer.EndpointRole?
    private var holdWaiter: (held: Bool, continuation: CheckedContinuation<Void, Error>)?

    init(ownership: MediaOwnership = .shared, audio: PhoneAudioActivation = PhoneAudioActivation(),
         permission: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }) {
        self.ownership = ownership
        self.audio = audio
        self.permission = permission
    }

    func prepareMedia() throws {
        guard !started, !closed else { throw PhoneEndpointError.alreadyStarted }
        if let lease {
            guard ownership.owner == lease else { throw PhoneEndpointError.alreadyStarted }
        } else {
            lease = try ownership.acquire(.phone)
        }
    }

    func connect(resolvedPeerAddress: String?,
                 claimAnswer: @escaping @MainActor () async throws -> PhoneCallAnswer) async throws {
        try prepareMedia()
        guard let acquired = lease else { throw CancellationError() }
        started = true
        let work = Task {
            try await ownership.waitForAudioHandoff(for: acquired)
            guard !closed, lease == acquired, ownership.owner == acquired else { throw CancellationError() }
            guard await permission() else {
                throw BasstokTransportError.mediaPermissionDenied
            }
            try Task.checkCancellation()
            guard !closed, lease == acquired, ownership.owner == acquired else { throw CancellationError() }
            try audio.prepare()
            ownership.audioHandoffConfigured(for: acquired)
            let answer = try await claimAnswer()
            try Task.checkCancellation()
            let peer: String
            if let resolvedPeerAddress { peer = resolvedPeerAddress }
            else { peer = try await PhoneRegistrarResolver.resolve(answer.registrarURI) }
            try Task.checkCancellation()
            guard !closed, answer.call.status == .connecting, !answer.answerToken.isEmpty,
                  answer.registrarURI.hasPrefix("sips:"),
                  !peer.isEmpty, peer.utf8.count <= 45,
                  !peer.utf8.contains(0) else { throw PhoneEndpointError.invalidAnswer }
            endpointRole = answer.endpointRole
            try await audio.wait()
            try Task.checkCancellation()
            let feedback = audio.feedback
            try await transport.start(answer, peer: peer) { [weak self] event in
                if event.mediaStarting || event.state == .ended { feedback.end() }
                else if event.state == .ringing { feedback.networkRinging() }
                Task { @MainActor [weak self] in await self?.receive(event) }
            }
            try Task.checkCancellation()
        }
        starting = work
        do {
            try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            starting = nil
        } catch {
            starting = nil
            // The owner closes CallKit on this publication before hangup waits
            // for audio deactivation. Keep the HTTP rejection available there.
            failure = error
            try await hangup()
            throw error
        }
    }

    func mute(_ muted: Bool) async throws {
        guard !closed else { throw PhoneEndpointError.invalidAnswer }
        try await transport.mute(muted)
    }

    func setAudioActive(_ active: Bool) async throws {
        try await transport.setAudioActive(active)
    }

    func hold(_ held: Bool) async throws {
        guard !closed, event?.state == .live, holdWaiter == nil else { throw PhoneEndpointError.invalidAnswer }
        if event?.held == held && event?.holdPending == false { return }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                holdWaiter = (held, continuation)
                Task {
                    do { try await transport.hold(held) }
                    catch { finishHold(error) }
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.finishHold(CancellationError())
                try? await self.hangup()
            }
        }
    }

    private func finishHold(_ error: Error? = nil) {
        let pending = holdWaiter
        holdWaiter = nil
        if let error { pending?.continuation.resume(throwing: error) }
        else { pending?.continuation.resume() }
    }

    func sendDigits(_ digits: String) async throws {
        guard !closed, event?.state == .live, event?.keypadAvailable == true else {
            throw PhoneEndpointError.invalidAnswer
        }
        try Task.checkCancellation()
        try await transport.sendDigits(digits)
    }

    func hangup() async throws {
        finishHold(CancellationError())
        audio.feedback.end()
        if let stopping { return try await stopping.value }
        closed = true
        let pending = starting
        pending?.cancel()
        let work = Task {
            if let pending { _ = await pending.result }
            try await transport.stop()
            try await audio.waitForDeactivation()
            if let lease { ownership.release(lease) }
            lease = nil
            isStopped = true
        }
        stopping = work
        do { try await work.value }
        catch {
            stopping = nil
            throw error
        }
    }

    private func receive(_ event: PhoneEndpointEvent) async {
        guard !closed || event.state == .ended else { return }
        self.event = event
        if event.state == .ended { finishHold(PhoneEndpointError.invalidAnswer) }
        else if event.state == .live, let pending = holdWaiter, !event.holdPending, event.held == pending.held {
            finishHold()
        }
        guard !closed else { return }
        do {
            if event.state == .ringing && endpointRole == .callee { try await transport.answer() }
            if event.state == .ended { try await hangup() }
        } catch {
            failure = error
            try? await hangup()
        }
    }

    deinit {
        starting?.cancel()
        let transport = transport
        let ownership = ownership
        let lease = lease
        let audio = audio
        Task { @MainActor in
            do {
                try await transport.stop()
                try await audio.waitForDeactivation()
                if let lease { ownership.release(lease) }
            } catch {}
        }
    }
}
