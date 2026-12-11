import AVFoundation
import Foundation
import Observation

@MainActor @Observable
final class PhoneRuntime {
    struct Source: Equatable {
        let account: PushAccount
        let token: String
    }

    private let api: BasstokAPI
    private let vault: SessionVault
    private let accounts: PushAccountStore
    private let microphoneAuthorized: () -> Bool
    private let makeEndpoint: (PhoneAudioActivation) -> any ForegroundPhoneEndpoint
    let system: SystemPhone
    private(set) var owner: ForegroundPhone?
    private(set) var source: Source?
    private var selected: Source?
    private(set) var foreground = false
    private var rebinding = false
    private var events: Task<Void, Never>?
    private var registration: Task<Void, Never>?
    private var registrationAgain = false
    private var deviceToken: String?
    private var tokenKnown = false
    private var registered: [String: String] = [:]
    private(set) var failure: String?
    private(set) var microphoneAllowed = false
    var expired: (PushAccount, String, Error) async -> Void = { _, _, _ in }
    var registering: Bool { registration != nil }
    var pushRegistered: Bool {
        guard let selected, let deviceToken, microphoneAllowed else { return false }
        return registered[selected.account.registrationID] == deviceToken
    }
    var isSelected: Bool { source != nil && source == selected }

    init(api: BasstokAPI, vault: SessionVault, accounts: PushAccountStore,
         system: SystemPhone = SystemPhone(),
         microphoneAuthorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
         makeEndpoint: @escaping (PhoneAudioActivation) -> any ForegroundPhoneEndpoint = { PhoneEndpoint(audio: $0) }) {
        self.api = api
        self.vault = vault
        self.accounts = accounts
        self.system = system
        self.microphoneAuthorized = microphoneAuthorized
        self.makeEndpoint = makeEndpoint
        precondition(accounts.purpose == .phone_call)
        system.bind(owner: { [weak self] in self?.owner }, authorize: { [weak self] wake in
            guard let self else { throw CancellationError() }
            return try await authorize(wake)
        }, wakeAdmitted: { [weak self] in self?.observeCall() },
           ended: { [weak self] in self?.reconcileOwner() },
           tokenChanged: { [weak self] in await self?.tokenChanged($0) })
    }

    func select(connection: AccountConnection?, memberID: String?, token: String?) {
        let next: Source?
        if let connection, let memberID, let token, connection.baseURL.scheme == "https" {
            let installation = PushRegistrationIdentity.installation()
            let account = PushAccount(origin: connection.baseURL, accountID: connection.accountID, memberID: memberID,
                registrationID: PushRegistrationIdentity.id(installation: installation, connection: connection,
                    memberID: memberID, sessionToken: token, purpose: "phone_call"), installation: installation, purpose: .phone_call)
            next = account.valid ? Source(account: account, token: token) : nil
        } else { next = nil }
        if selected != next { failure = nil }
        selected = next
        if let next, let source, source.account.origin == next.account.origin, source != next { owner?.close() }
        reconcileOwner()
    }

    func setForeground(_ value: Bool) {
        foreground = value
        reconcileOwner()
    }

    func tokenChanged(_ token: Data?) async {
        tokenKnown = true
        deviceToken = token.flatMap { data in
            !data.isEmpty && data.count <= 256 ? data.map { String(format: "%02x", $0) }.joined() : nil
        }
        await refreshRegistration()
    }

    private var occupied: Bool {
        system.hasCall || owner?.call != nil || owner?.hasOwnedAttempt == true || owner?.outgoingNumber != nil
    }

    private func reconcileOwner() {
        guard !rebinding else { return }
        if !occupied, owner?.message == nil { bind(selected) }
        observeCall()
    }

    private func saved(_ candidate: Source) async throws {
        guard try await vault.token(for: candidate.account.connection) == candidate.token,
              candidate.account.matches(token: candidate.token) else { throw CancellationError() }
    }

    private func current(_ candidate: Source) async throws {
        do {
            try await saved(candidate)
            guard source == candidate, microphoneAuthorized() else { throw CancellationError() }
        } catch {
            if source == candidate { owner?.close(); system.end() }
            throw error
        }
        // A cancelled reader relinquishes this observation, not the call.
        try Task.checkCancellation()
    }

    private func admitted(_ candidate: Source) async throws {
        try await saved(candidate)
        try Task.checkCancellation()
        guard accounts.accounts.contains(candidate.account), microphoneAuthorized(),
              !tokenKnown || deviceToken != nil else { throw CancellationError() }
    }

    private func failed(_ candidate: Source, error: Error) async {
        guard (error as? BasstokAPIError)?.isSessionExpired == true else { return }
        _ = try? await vault.removeToken(ifMatching: candidate.token, for: candidate.account.connection)
        try? accounts.remove(candidate.account)
        registered[candidate.account.registrationID] = nil
        if selected == candidate { selected = nil; failure = nil }
        if source == candidate { owner?.close(); system.end() }
        await expired(candidate.account, candidate.token, error)
    }

    func rememberSelected() async {
        for account in accounts.accounts {
            do {
                if let token = try await vault.token(for: account.connection), account.matches(token: token) { continue }
                try accounts.remove(account)
            } catch { }
        }
        if let selected {
            do {
                try await saved(selected)
                if self.selected == selected { try accounts.remember(selected.account) }
            } catch {
                if self.selected == selected { failure = localized("Device notifications could not connect. Try again.") }
            }
        }
        let identities = Set(accounts.accounts.map(\.registrationID))
        registered = registered.filter { identities.contains($0.key) }
    }

    func refreshRegistration() async {
        microphoneAllowed = microphoneAuthorized()
        if !microphoneAllowed { owner?.close(); system.end() }
        if let registration {
            registrationAgain = true
            await registration.value
            return
        }
        let task = Task {
            defer { registration = nil }
            repeat {
                registrationAgain = false
                await rememberSelected()
                if let source, (try? await saved(source)) == nil { owner?.close(); system.end() }
                guard !Task.isCancelled else { return }
                let token = microphoneAllowed ? deviceToken : nil
                if token == nil && microphoneAllowed && !tokenKnown { continue }
                let retained = accounts.accounts
                for offset in stride(from: 0, to: retained.count, by: 4) {
                    guard !Task.isCancelled else { return }
                    await withTaskGroup(of: Void.self) { group in
                        for account in retained[offset..<min(offset + 4, retained.count)] {
                            group.addTask { await self.register(account, token: token) }
                        }
                    }
                }
            } while registrationAgain && !Task.isCancelled
        }
        registration = task
        await task.value
    }

    private func register(_ account: PushAccount, token: String?) async {
        guard let session = try? await vault.token(for: account.connection), account.matches(token: session) else { return }
        let candidate = Source(account: account, token: session)
        do {
            let client = try await api.savedAccountSession(connection: account.connection, token: session)
            try await client.validateSavedAccount(memberID: account.memberID)
            try await saved(candidate)
            guard accounts.accounts.contains(account), !Task.isCancelled else { return }
            if let token {
                guard deviceToken == token, microphoneAuthorized() else { return }
                try await client.registerPush(id: account.registrationID, token: token, purpose: "phone_call")
                if (try? await saved(candidate)) != nil, accounts.accounts.contains(account),
                   deviceToken == token, microphoneAuthorized(), !Task.isCancelled {
                    registered[account.registrationID] = token
                    if selected == candidate { failure = nil }
                } else { try? await client.deletePushRegistration(id: account.registrationID) }
            } else {
                try await client.deletePushRegistration(id: account.registrationID)
                registered[account.registrationID] = nil
            }
        } catch {
            await failed(candidate, error: error)
            if selected == candidate, !(error is CancellationError) {
                registered[account.registrationID] = nil
                failure = (error as? BasstokAPIError)?.status == 503
                    ? localized("Call notifications are unavailable for this Account.")
                    : localized("Device notifications could not connect. Try again.")
            }
        }
    }

    func removeSelectedRegistration() async {
        guard let candidate = selected else { return }
        selected = nil
        try? accounts.remove(candidate.account)
        registered[candidate.account.registrationID] = nil
        failure = nil
        if source == candidate { owner?.close(); system.end() }
        await registration?.value
        guard let client = try? await api.savedAccountSession(connection: candidate.account.connection, token: candidate.token) else { return }
        try? await client.deletePushRegistration(id: candidate.account.registrationID)
    }

    func authorize(_ wake: PhoneWake) async throws -> PhoneCall {
        let candidates = accounts.accounts.filter { $0.accountID == wake.accountID && $0.memberID == wake.memberID }
        guard candidates.count == 1, let account = candidates.first,
              owner?.call == nil, owner?.hasOwnedAttempt != true,
              let token = try await vault.token(for: account.connection) else { throw CancellationError() }
        let candidate = Source(account: account, token: token)
        try await admitted(candidate)
        let client = try await api.savedAccountSession(connection: account.connection, token: token)
        do {
            try await client.validateSavedAccount(memberID: account.memberID)
            try await admitted(candidate)
            guard try await client.hasPhonePushRegistration(account.registrationID) else { throw CancellationError() }
            let call = try await client.phoneCall(callID: wake.callID)
            try await admitted(candidate)
            guard wake.expires > Date(), call.id == wake.callID, call.direction == .incoming, call.status == .ringing,
                  !call.owner.isPersonal || call.owner == .personal(memberID: account.memberID),
                  owner?.call == nil, owner?.hasOwnedAttempt != true else { throw CancellationError() }
            bind(candidate)
            return call
        } catch { await failed(candidate, error: error); throw error }
    }

    func dial(source: PhoneDialSource, number: String, recipient: KeypadRecipient? = nil, retrying: Bool = false) -> Bool {
        guard foreground, let selected, !occupied, microphoneAuthorized(), PhoneCall.validNumber(number) else { return false }
        bind(selected)
        guard let owner, owner.canDial else { return false }
        if !retrying { owner.resetAttemptPresentation() }
        owner.rememberOutgoing(source: source, number: number, recipient: recipient)
        let started = system.start(number: number) { [weak self, weak owner] in
            guard let self, self.source == selected else { return }
            owner?.dialCall(source: source, number: number)
            observeCall()
        }
        if !started { owner.systemStartFailed() }
        return started
    }

    // Retry is a new deliberate call to the same external number and route.
    // Refresh its preview without borrowing a replacement Account or changing
    // the sending identity or price the person already reviewed.
    func retry(_ expected: ForegroundPhone) async {
        guard foreground, let selected, source == selected, owner === expected,
              expected.canRetry, let dial = expected.lastDial else { return }
        do {
            var retrySource = dial.source
            if case let .preview(reviewed) = dial.source {
                try await current(selected)
                let client = try await api.savedAccountSession(connection: selected.account.connection, token: selected.token)
                let refreshed = try await client.phoneCallPreview(number: dial.number, selection: reviewed.route.selection,
                    callerIDChoice: reviewed.callerIDChoice)
                try await current(selected)
                let sameTerms: Bool
                switch (reviewed.allowance, refreshed.allowance) {
                case let (.basstok(old, _, before, previousQuote), .basstok(new, _, after, nextQuote)):
                    sameTerms = old == new && (previousQuote == nil) == (nextQuote == nil) &&
                        ((previousQuote == nil && reviewed.trial == nil) || before == after) &&
                        previousQuote?.includedSeconds == nextQuote?.includedSeconds
                case (.provider, .provider): sameTerms = true
                default: sameTerms = false
                }
                guard reviewed.route == refreshed.route, reviewed.outgoingIdentity == refreshed.outgoingIdentity,
                      reviewed.trial == refreshed.trial, sameTerms else {
                    throw BasstokAPIError(status: 409, code: "call_preview_changed",
                        message: "Calling terms changed", retryable: false, retryAfter: nil)
                }
                guard refreshed.available else {
                    throw BasstokAPIError(status: 402, code: "allowance_exhausted",
                        message: "Calling allowance is used up", retryable: false, retryAfter: nil)
                }
                retrySource = .preview(refreshed)
            }
            try Task.checkCancellation()
            guard source == selected, self.selected == selected, owner === expected,
                  expected.canRetry, expected.lastDial == dial else { return }
            if !self.dial(source: retrySource, number: dial.number, recipient: dial.recipient, retrying: true) {
                expected.retryFailed(PhoneEndpointError.invalidAnswer)
            }
        } catch {
            guard !Task.isCancelled, source == selected, self.selected == selected,
                  owner === expected, expected.lastDial == dial else { return }
            expected.retryFailed(error)
        }
    }

    func signal() { reconcileOwner(); owner?.signal() }

    func revokeSelected(sharedLineID: String? = nil) {
        guard isSelected else { return }
        if let sharedLineID, owner?.call?.sharedLineID != sharedLineID && owner?.outgoingSharedLineID != sharedLineID { return }
        owner?.close()
        system.end()
    }

    func clearMessage() { owner?.clearMessage(); reconcileOwner() }

    func clearMessage(for expected: ForegroundPhone) {
        guard owner === expected else { return }
        clearMessage()
    }

    private func bind(_ next: Source?) {
        guard source != next || owner?.closed == true else { return }
        guard owner?.hasOwnedAttempt != true else { return }
        rebinding = true
        defer { rebinding = false }
        events?.cancel(); events = nil
        owner?.close()
        owner = nil
        source = next
        guard let next else { return }
        let client = Task { try await api.savedAccountSession(connection: next.account.connection, token: next.token) }
        owner = ForegroundPhone(list: { [weak self] in
            guard let self else { throw CancellationError() }
            do {
                try await current(next)
                let calls = try await client.value.phoneCalls()
                try await current(next)
                return calls
            } catch { await failed(next, error: error); throw error }
        }, answer: { [weak self] callID, answerID in
            guard let self else { throw CancellationError() }
            do {
                try await current(next)
                return try await client.value.answerPhoneCall(callID: callID, answerID: answerID)
            } catch { await failed(next, error: error); throw error }
        }, leave: { callID in try? await client.value.leavePhoneCall(callID: callID) },
           dial: { [weak self] source, number, attemptID in
            guard let self else { throw CancellationError() }
            do {
                try await current(next)
                guard system.hasTelephoneCall else { throw CancellationError() }
                if case let .preview(preview) = source {
                    guard preview.valid, preview.number == number else { throw PhoneEndpointError.invalidAnswer }
                    let answer: PhoneCallAnswer
                    switch preview.route {
                    case .managed:
                        answer = try await client.value.dialManagedPhoneCall(number: number, attemptID: attemptID, preview: preview)
                    case let .privateLine(line, connection):
                        answer = try await client.value.dialPrivatePhoneCall(lineID: line, connectionID: connection,
                            number: number, attemptID: attemptID, preview: preview)
                    case let .sharedLine(line, connection):
                        answer = try await client.value.dialSharedPhoneCall(lineID: line, connectionID: connection,
                            number: number, attemptID: attemptID, preview: preview)
                    }
                    try await current(next)
                    guard answer.call.owner == (preview.route.sharedLineID.map { .shared(lineID: $0) } ?? .personal(memberID: next.account.memberID)) else {
                        throw PhoneEndpointError.invalidAnswer
                    }
                    return answer
                }
                if source == .managed {
                    let answer = try await client.value.dialManagedPhoneCall(number: number, attemptID: attemptID)
                    guard answer.call.owner == .personal(memberID: next.account.memberID) else {
                        throw PhoneEndpointError.invalidAnswer
                    }
                    return answer
                }
                if case let .privateLine(lineID, connectionID) = source {
                    let lines = try await client.value.privatePhoneLines()
                    try await current(next)
                    guard system.hasTelephoneCall, lines.contains(where: {
                        $0.id == lineID && $0.owner == .personal(memberID: next.account.memberID) &&
                            $0.calling?.connectionID == connectionID
                    }) else { throw CancellationError() }
                    let answer = try await client.value.dialPrivatePhoneCall(lineID: lineID, connectionID: connectionID,
                        number: number, attemptID: attemptID)
                    guard answer.call.owner == .personal(memberID: next.account.memberID), answer.call.lineID == lineID else {
                        throw PhoneEndpointError.invalidAnswer
                    }
                    return answer
                }
                guard case let .sharedLine(lineID, connectionID) = source else { throw CancellationError() }
                let calling = try await client.value.sharedCalling()
                try await current(next)
                guard system.hasTelephoneCall, calling.lines.contains(where: { $0.id == lineID && $0.connectionID == connectionID })
                else { throw CancellationError() }
                let answer = try await client.value.dialSharedPhoneCall(lineID: lineID, connectionID: connectionID,
                    number: number, attemptID: attemptID)
                try await current(next)
                return answer
            } catch { await failed(next, error: error); throw error }
        }, makeEndpoint: { [weak self] in
            self?.makeEndpoint(self?.system.audio ?? PhoneAudioActivation()) ?? PhoneEndpoint()
        }, retired: { [weak self] in self?.reconcileOwner() },
           incoming: { [weak self] in self?.system.incoming($0, account: next.account) },
           mayPresent: { [weak self] in self?.system.canPresent($0, account: next.account) == true },
           admitted: { [weak self] in self?.system.admitted() },
           connected: { [weak self] in self?.system.live() },
           ended: { [weak self] in self?.system.end() })
    }

    private func observeCall() {
        guard !rebinding else { return }
        guard system.hasTelephoneCall, let callID = system.uuid, let source, !(foreground && isSelected) else {
            events?.cancel(); events = nil
            return
        }
        guard events == nil else { return }
        events = Task { [weak self] in
            guard let self else { return }
            var cursor: String?
            for attempt in 0..<3 {
                do {
                    try await current(source)
                    let client = try await api.savedAccountSession(connection: source.account.connection, token: source.token)
                    let stream = try await client.foregroundEvents(scope: .member(source.account.memberID), cursor: cursor)
                    for try await signal in stream {
                        guard !Task.isCancelled, system.uuid == callID else { return }
                        try await current(source)
                        guard system.uuid == callID, !Task.isCancelled else { return }
                        cursor = signal.cursor ?? cursor
                        if signal.type == "authentication-expired" {
                            await failed(source, error: BasstokAPIError(status: 401, code: "invalid_session",
                                message: localized("Session expired"), retryable: false, retryAfter: nil))
                            return
                        }
                        if ["access-revoked", "resource-unavailable"].contains(signal.type) { owner?.close(); system.end(); return }
                        if ["ready", "reset", "phone-call"].contains(signal.type) { owner?.signal() }
                    }
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled, system.uuid == callID, self.source == source else { return }
                    await failed(source, error: error)
                    guard isTemporaryPhoneReadFailure(error) || (error as? URLError)?.code == .cancelled else {
                        if self.source == source, system.uuid == callID { owner?.close(); system.end() }
                        return
                    }
                }
                guard self.source == source, system.uuid == callID, !Task.isCancelled else { return }
                if attempt < 2 { do { try await Task.sleep(for: .seconds(2 << attempt)) } catch { return } }
            }
        }
    }
}
