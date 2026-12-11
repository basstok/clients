import SwiftUI


enum AccountPhoneNumberAction: Sendable, Equatable {
    case load, checkSetup, release
    case setUp(token: String?)
    case faxDetection(number: String, enabled: Bool)
}

enum SettingsReceivingService: CaseIterable, Hashable {
    case calls, texts, fax

    var title: String {
        switch self { case .calls: localized("Phone"); case .texts: localized("Text Messages"); case .fax: localized("Fax") }
    }
    var symbol: String {
        switch self { case .calls: "phone.fill"; case .texts: "phone.bubble.fill"; case .fax: "faxmachine" }
    }
    var identifier: String {
        switch self { case .calls: "service-calling"; case .texts: "service-texts"; case .fax: "service-fax" }
    }
}

struct AccountPhoneNumber: Decodable, Sendable, Equatable {
    enum Assignment: String, Decodable, Sendable {
        case notAssigned = "not_assigned"
        case pending, assigned, suspended
        case releasePending = "release_pending"
        case released
    }

    enum Readiness: String, Decodable, Sendable {
        case ready, connecting, suspended, unavailable
        case notConnected = "not_connected"
        case setupRequired = "setup_required"
        case notSupported = "not_supported"
        case providerSetup = "provider_setup"
        case paidPlanRequired = "paid_plan_required"
        case limitReached = "limit_reached"

        var title: String {
            switch self {
            case .ready: localized("Ready")
            case .connecting: localized("Connecting")
            case .suspended: localized("Paused")
            case .unavailable: localized("Couldn’t check")
            case .notConnected, .setupRequired, .providerSetup: localized("Not ready")
            case .paidPlanRequired: localized("Paid plan required")
            case .limitReached: localized("Limit reached")
            case .notSupported: localized("Not available")
            }
        }
    }

    let state: Assignment
    let number: String?
    let canEnsure: Bool
    let canRelease: Bool
    let releaseOnExpiry: Bool
    let setupToken: String?
    let calls: Readiness
    let outgoingCalls: Readiness
    let textMessages: Readiness
    let receivingTexts: Readiness
    let receivingFaxes: Readiness
    let automaticFaxDetectionEnabled: Bool
    let automaticFaxDetectionAvailable: Bool

    enum CodingKeys: String, CodingKey {
        case state, number, calls
        case canEnsure = "can_ensure"
        case canRelease = "can_release"
        case releaseOnExpiry = "release_on_expiry", setupToken = "setup_token"
        case outgoingCalls = "outgoing_calls"
        case textMessages = "text_messages"
        case receivingTexts = "receiving_texts"
        case receivingFaxes = "receiving_faxes"
        case automaticFaxDetectionEnabled = "automatic_fax_detection_enabled"
        case automaticFaxDetectionAvailable = "automatic_fax_detection_available"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = try values.decode(Assignment.self, forKey: .state)
        number = try values.decodeIfPresent(String.self, forKey: .number)
        canEnsure = try values.decode(Bool.self, forKey: .canEnsure)
        canRelease = try values.decode(Bool.self, forKey: .canRelease)
        releaseOnExpiry = try values.decodeIfPresent(Bool.self, forKey: .releaseOnExpiry) ?? false
        setupToken = try values.decodeIfPresent(String.self, forKey: .setupToken)
        calls = try values.decode(Readiness.self, forKey: .calls)
        outgoingCalls = try values.decode(Readiness.self, forKey: .outgoingCalls)
        textMessages = try values.decode(Readiness.self, forKey: .textMessages)
        receivingTexts = try values.decode(Readiness.self, forKey: .receivingTexts)
        receivingFaxes = try values.decode(Readiness.self, forKey: .receivingFaxes)
        automaticFaxDetectionEnabled = try values.decodeIfPresent(Bool.self, forKey: .automaticFaxDetectionEnabled) ?? false
        automaticFaxDetectionAvailable = try values.decodeIfPresent(Bool.self, forKey: .automaticFaxDetectionAvailable) ?? false
        let hasNumber = state == .assigned || state == .suspended || state == .releasePending
        guard hasNumber == (number != nil), number.map(PhoneCall.validNumber) ?? true,
              !canEnsure || state == .notAssigned || state == .pending || state == .assigned,
              !canRelease || hasNumber,
              setupToken.map(Self.validSetupToken) ?? true,
              setupToken == nil || (state == .notAssigned && canEnsure),
              !automaticFaxDetectionEnabled || state == .assigned || state == .suspended,
              !automaticFaxDetectionAvailable || state == .assigned,
              state == .assigned || ![calls, outgoingCalls, textMessages, receivingTexts, receivingFaxes].contains(.ready)
        else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid number status")) }
    }

    var hasNumberToManage: Bool { state != .notAssigned && state != .released }

    static func validSetupToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Settings describes an actually receiving service, not an outgoing caller
    // identity, private verification number or an ability to buy/ensure one.

    func receivingNumber(for service: SettingsReceivingService) -> String? {
        guard state == .assigned, let number, PhoneCall.validNumber(number) else { return nil }
        return incomingReadiness(for: service) == .ready ? number : nil
    }

    func incomingReadiness(for service: SettingsReceivingService) -> Readiness {
        switch service { case .calls: calls; case .texts: receivingTexts; case .fax: receivingFaxes }
    }

    var explanation: String {
        switch state {
        case .notAssigned: localized(canEnsure ? "Set up a number for your Basstok account." :
            "Number setup isn’t available for this account yet. Your existing services are unchanged.")
        case .pending: localized("Your number is being set up. Check setup to confirm its status.")
        case .assigned: localized("Your Basstok number. Check each service’s availability below.")
        case .suspended: localized("Your number is paused. Check your plan to restore eligible services.")
        case .releasePending: localized("Your number is being released. New calls and texts are stopped.")
        case .released: localized("This number has been released and is no longer yours.")
        }
    }

    func callingExplanation(number sender: String) -> String? {
        guard number == sender else { return nil }
        return localized(calls == .ready ? "Your Basstok number. People can call you here." :
            "Your Basstok number. Check My Number for incoming-call availability.")
    }
}

// Disposable proof of one fresh current-owner read. Both the Settings row and
// its destination use it; a cache value alone never creates receiving access.
@MainActor @Observable
final class SettingsReceivingNumber {
    private var value: AccountPhoneNumber?
    private var owner: MemberIdentity?
    private var scope: PersonalPresentation.Scope?
    private var fence: AppState.PresentationPublicationFence?
    private var requestID = UUID()
    private(set) var loading = false

    func clear() {
        requestID = UUID(); value = nil; owner = nil; scope = nil; fence = nil; loading = false
    }

    func number(for service: SettingsReceivingService, in state: AppState, owner expectedOwner: MemberIdentity?) -> String? {
        status(in: state, owner: expectedOwner)?.receivingNumber(for: service)
    }

    func status(in state: AppState, owner expectedOwner: MemberIdentity?) -> AccountPhoneNumber? {
        guard state.isAuthenticated, !state.isCommunityContext, !state.accountPresentationUnavailable,
              state.memberSafety?.canUseManagedPhone == true, let owner, owner == expectedOwner,
              owner == state.currentMemberIdentity, scope == state.personalPresentationScope,
              let fence, state.canPublishPresentation(fence), let value,
              state.cachedAccountPhoneNumber == value else { return nil }
        return value
    }

    func load(in state: AppState, owner expectedOwner: MemberIdentity?) async {
        clear()
        guard !Task.isCancelled, state.isAuthenticated, !state.isCommunityContext,
              !state.accountPresentationUnavailable, state.memberSafety?.canUseManagedPhone == true,
              let expectedOwner, state.currentMemberIdentity == expectedOwner else { return }
        let identity = requestID
        let capturedScope = state.personalPresentationScope
        let capturedFence = state.presentationPublicationFence()
        loading = true
        defer { if identity == requestID { loading = false } }
        do {
            let result = try await state.accountPhoneNumber(.load)
            try Task.checkCancellation()
            guard identity == requestID, state.canPublishPresentation(capturedFence),
                  capturedScope == state.personalPresentationScope, expectedOwner == state.currentMemberIdentity,
                  state.isAuthenticated, !state.isCommunityContext, !state.accountPresentationUnavailable,
                  state.memberSafety?.canUseManagedPhone == true,
                  state.cachedAccountPhoneNumber == result else { return }
            value = result; owner = expectedOwner; scope = capturedScope; fence = capturedFence
        } catch {
            if identity == requestID { clear() }
        }
    }
}

struct PhoneNumberSetupView: View {
    @Environment(AppState.self) private var state
    @State private var current: AccountPhoneNumber?
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()
    @State private var failure: String?
    @State private var confirmsRelease = false
    @State private var setupReview: AccountPhoneNumber?
    @State private var faxConsentNumber: String?
    private var displayedStatus: AccountPhoneNumber? {
        current ?? (failure == nil ? state.cachedAccountPhoneNumber : nil)
    }
    private var faxDisclosure: String {
        localized("Basstok answers before your device rings to listen for a fax tone. The caller’s carrier may start charging when Basstok answers.")
    }

    var body: some View {
        Form {
            if let current = displayedStatus {
            Section {
                if let number = current.number {
                    LabeledContent(localized("My Number")) {
                        PhoneNumberText(number: number).textSelection(.enabled)
                            .accessibilityIdentifier("assigned-phone-number")
                    }
                } else {
                    Text(localized("No number assigned")).foregroundStyle(.secondary)
                }
            } footer: {
                Text(current.explanation)
            }
            }
            if let current = displayedStatus {
                if current.number != nil {
                    Section {
                        readiness("Receive calls", current.calls)
                        readiness("Make calls", current.outgoingCalls)
                        readiness("Receive texts", current.receivingTexts)
                        readiness("Send texts", current.textMessages)
                        readiness("Receive faxes", current.receivingFaxes)
                    } footer: {
                        Text(localized("Incoming calls also need call notifications on this device. Fax sending uses its own displayed number."))
                    }
                }
                if let number = current.number, current.automaticFaxDetectionAvailable || current.automaticFaxDetectionEnabled {
                    Section {
                        Toggle(localized("Automatic Fax Detection"), isOn: Binding(
                            get: { current.automaticFaxDetectionEnabled },
                            set: { enabled in
                                if enabled { faxConsentNumber = number }
                                else { setFaxDetection(false, for: number) }
                            }
                        ))
                        .disabled(operation != nil || failure != nil || self.current != current || state.cachedAccountPhoneNumber != current)
                        .accessibilityIdentifier("phone-number-fax-detection")
                    } footer: {
                        Text(faxDisclosure)
                    }
                }
                if current.canEnsure {
                    Section {
                        Button(localized(current.state == .notAssigned ? "Set up my number" : "Check setup")) {
                            if current.state == .notAssigned { setupReview = current }
                            else { perform(.checkSetup) }
                        }
                        .disabled(operation != nil || failure != nil || self.current != current)
                        .accessibilityIdentifier("phone-number-ensure")
                    } footer: {
                        if current.releaseOnExpiry { Text(numberReleaseTerms) }
                    }
                } else if current.state == .releasePending {
                    Section {
                        Button(localized("Check release")) { perform(.release) }
                            .accessibilityIdentifier("phone-number-check-release")
                    }
                }
            }
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("phone-number-failure")
                    Button(localized("Try again")) { perform(.load) }
                }
            }
            if displayedStatus?.canRelease == true, displayedStatus?.state != .releasePending {
                Section {
                    Button(localized("Release number"), role: .destructive) { confirmsRelease = true }
                        .accessibilityIdentifier("phone-number-release")
                }
            }
        }
        .navigationTitle(localized("My Number"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(.load) }
        .task(id: state.sessionAuthorizationContextID) { await load(.load) }
        .confirmationDialog(localized("Release your number?"), isPresented: $confirmsRelease, titleVisibility: .visible) {
            Button(localized("Release number"), role: .destructive) { perform(.release) }
        } message: {
            Text(localized("Calls and texts to this number will stop. You may not be able to get the same number again."))
        }
        .confirmationDialog(localized("Set up my number"), isPresented: Binding(
            get: { setupReview != nil },
            set: { if !$0 { setupReview = nil } }
        ), titleVisibility: .visible, presenting: setupReview) { reviewed in
            Button(localized("Set up my number")) {
                guard current == reviewed, state.cachedAccountPhoneNumber == reviewed,
                      reviewed.state == .notAssigned, reviewed.canEnsure, failure == nil else { return }
                perform(.setUp(token: reviewed.setupToken))
            }
            .accessibilityIdentifier("phone-number-confirm-setup")
            Button(localized("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(numberReleaseTerms)
        }
        .alert(localized("Turn On Fax Detection?"), isPresented: Binding(
            get: { faxConsentNumber != nil },
            set: { if !$0 { faxConsentNumber = nil } }
        ), presenting: faxConsentNumber) { number in
            Button(localized("Turn On")) { setFaxDetection(true, for: number) }
            Button(localized("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(faxDisclosure)
        }
        .onChange(of: state.presentationPublicationFence()) {
            operationID = UUID()
            operation?.cancel(); operation = nil; current = nil; failure = nil; confirmsRelease = false
            faxConsentNumber = nil; setupReview = nil
        }
        .onDisappear {
            operationID = UUID()
            operation?.cancel(); operation = nil; current = nil; faxConsentNumber = nil; setupReview = nil
        }
    }

    private var numberReleaseTerms: String {
        localized("Your number stays yours through the paid period and any renewal grace period. After that, it is released and may be assigned to someone else.")
    }

    private func readiness(_ title: String, _ value: AccountPhoneNumber.Readiness) -> some View {
        LabeledContent(localized(title), value: value.title)
    }

    private func setFaxDetection(_ enabled: Bool, for number: String) {
        guard failure == nil, let current, current == state.cachedAccountPhoneNumber, current.number == number,
              current.automaticFaxDetectionEnabled != enabled, !enabled || current.automaticFaxDetectionAvailable else { return }
        perform(.faxDetection(number: number, enabled: enabled))
    }

    private func perform(_ action: AccountPhoneNumberAction) {
        guard operation == nil else { return }
        let identity = UUID()
        operationID = identity
        operation = Task {
            defer { if operationID == identity { operation = nil } }
            await load(action)
        }
    }

    @MainActor private func load(_ action: AccountPhoneNumberAction) async {
        failure = nil
        do {
            let value = try await state.accountPhoneNumber(action)
            try Task.checkCancellation()
            current = value
        } catch is CancellationError {
        } catch {
            if case .faxDetection = action {
                current = nil
                failure = localized("Couldn’t confirm the fax setting. Check again before making changes.")
            } else {
                if !isTemporaryPhoneReadFailure(error) { current = nil }
                failure = localized("Couldn’t confirm your number. Check again before making changes.")
            }
        }
    }
}
