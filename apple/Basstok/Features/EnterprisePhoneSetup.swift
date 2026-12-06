import Observation
import SwiftUI

// One transient owner for form/task state;
// row insertion/removal and scrolling never own credential cleanup.
@MainActor @Observable
final class EnterprisePhoneSetupState {
    enum Action: Sendable {
        case load, connect(PrivatePhoneProviderInput), remove
        case faxReceiving(connectionID: String, enabled: Bool)
    }
    enum Failure: Equatable {
        case statusUnavailable, changeUnconfirmed
        var message: String {
            localized(self == .statusUnavailable
                ? "Couldn’t load this service. Refresh its status to try again."
                : "Couldn’t confirm this change. Refresh its status before making changes.")
        }
    }
    private struct StatusContext: Equatable {
        let authorization: UUID
        let scope: PersonalPresentation.Scope
        @MainActor init(_ state: AppState) {
            authorization = state.sessionAuthorizationContextID
            scope = state.personalPresentationScope
        }
    }
    private var statusContext: StatusContext?
    let requestedChat: ChatLocator?
    var calling: ChatCalling?
    var privateSetup: PrivatePhoneSetup?
    var selection = PrivatePhoneSetupSelection.automatic
    var newLineID = UUID().uuidString.lowercased()
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    var busy = false
    var failure: Failure?
    var registrar = ""
    var username = ""
    var password = ""
    var port = "5061"
    var realm = ""
    var confirmsDisconnect = false
    var confirmsFax = false
    var confirmsReplacement = false

    init(chatID: ChatLocator? = nil) {
        requestedChat = chatID
    }

    var entitled: Bool {
        if requestedChat == nil { return privateSetup?.entitled == true }
        return calling?.enterprise == true && calling?.enterpriseUntilMs.map {
            Date(timeIntervalSince1970: Double($0) / 1_000) > Date()
        } == true
    }
    var hasStatus: Bool { requestedChat == nil ? privateSetup != nil : calling != nil }
    func hasCurrentStatus(in state: AppState) -> Bool {
        hasStatus && statusContext == StatusContext(state) && state.isAuthenticated && !state.accountPresentationUnavailable
    }
    func canManage(in state: AppState) -> Bool {
        guard hasCurrentStatus(in: state) else { return false }
        if requestedChat == nil { return privateSetup?.line != nil || state.member?.systemLabels.contains(.manager) == true }
        return calling?.canManage == true
    }
    func permitsConnection(in state: AppState) -> Bool {
        guard hasCurrentStatus(in: state) else { return false }
        if requestedChat == nil {
            return state.member?.systemLabels.contains(.manager) == true && privateSetup?.permitsConnection == true
        }
        return canManage(in: state) && entitled
    }
    var permitsUse: Bool { requestedChat == nil ? privateSetup?.permitsConnection == true : entitled }
    var connectionID: String? {
        requestedChat == nil ? privateSetup?.line?.calling?.connectionID : calling?.connection?.connectionID
    }
    var faxReceivingEnabled: Bool {
        requestedChat == nil ? privateSetup?.line?.calling?.receivingFaxes == true : calling?.connection?.faxReceivingEnabled == true
    }
    var faxReceivingSupported: Bool { requestedChat == nil || calling?.faxReceivingSupported == true }
    var planCheckedAtMs: Int64? { requestedChat == nil ? privateSetup?.plan?.checkedAtMs : calling?.planCheckedAtMs }
    var enterpriseStatus: String {
        if requestedChat == nil, privateSetup?.plan == nil { return localized("Checked when connecting") }
        return localized(entitled ? "Active" : "Required")
    }
    var faxSendingStatus: String {
        if requestedChat == nil, privateSetup?.faxSendingAvailable == nil { return localized("Not checked") }
        let available = requestedChat == nil ? privateSetup?.faxSendingAvailable == true : calling?.faxSendingAvailable == true
        return localized(entitled && available ? "Available to submit" : "Unavailable")
    }

    var statusText: String {
        if requestedChat == nil {
            if connectionID == nil { return localized("No provider connected.") }
            if !permitsUse { return localized("An active Enterprise plan is required to use this provider.") }
            return localized("Provider configured. Call and device readiness still need to be checked.")
        }
        guard let calling else { return "" }
        if calling.connection == nil { return localized("No provider connected.") }
        if !entitled { return localized("An active Enterprise plan is required to use this provider.") }
        switch calling.registration {
        case .notConnected: return localized("No provider connected.")
        case .unavailable: return localized("Provider unavailable. Check your service and connection details.")
        case .connecting: return localized("Connecting to provider…")
        case .reconnecting: return localized("Reconnecting…")
        case .registered: return localized("Provider connected. Call and device readiness still need to be checked.")
        }
    }

    func connect(in state: AppState) {
        guard permitsConnection(in: state), let selectedPort = UInt16(port), selectedPort > 0 else { clearDraft(); return }
        let input = PrivatePhoneProviderInput(registrar: registrar, username: username, password: password,
                                             port: selectedPort, realm: realm)
        clearDraft()
        perform(.connect(input), in: state)
    }

    private func clearDraft() { registrar = ""; username = ""; password = ""; port = "5061"; realm = "" }

    func reset() {
        generation = UUID()
        operation?.cancel()
        operation = nil
        busy = false
        calling = nil
        privateSetup = nil
        statusContext = nil
        selection = .automatic
        newLineID = UUID().uuidString.lowercased()
        failure = nil
        confirmsDisconnect = false
        confirmsFax = false
        confirmsReplacement = false
        clearDraft()
    }

    func perform(_ action: Action, in state: AppState) {
        guard !busy else { return }
        switch action {
        case .load: break
        case .connect: guard permitsConnection(in: state) else { clearDraft(); return }
        case .remove, .faxReceiving: guard canManage(in: state) else { clearDraft(); return }
        }
        let admitted = generation
        let context = StatusContext(state)
        busy = true
        failure = nil
        let selected = selection
        let line = privateSetup?.line
        if case .load = action {
            if statusContext != context { calling = nil; privateSetup = nil; statusContext = nil }
        } else { calling = nil; privateSetup = nil; statusContext = nil }
        operation = Task {
            defer { if generation == admitted { busy = false } }
            do {
                guard generation == admitted, context == StatusContext(state), !Task.isCancelled else { return }
                if let requestedChat {
                    guard requestedChat.ownerAccountID == state.connection?.accountID,
                          !state.isChatUnavailable(requestedChat) else { throw BasstokTransportError.invalidResponse }
                    let sharedAction: ChatCallingAction
                    switch action {
                    case .load: sharedAction = .load
                    case let .connect(input): sharedAction = .connect(ChatCallingInput(registrar: input.registrar,
                        username: input.username, password: input.password, port: input.port, realm: input.realm))
                    case .remove: sharedAction = .remove
                    case let .faxReceiving(connectionID, enabled): sharedAction = .faxReceiving(connectionID: connectionID, enabled: enabled)
                    }
                    let result = try await state.chatCalling(chatID: requestedChat, action: sharedAction)
                    guard generation == admitted, context == StatusContext(state), !Task.isCancelled else { return }
                    calling = result
                } else {
                    guard !state.isCommunityContext, let memberID = state.member?.id else { throw BasstokTransportError.invalidResponse }
                    let lineID = line?.id ?? newLineID
                    let result = try await state.withPhoneAuthorization { api in
                        let captured = try await api.capturedSession()
                        let next: PrivatePhoneSetupSelection
                        switch action {
                        case .load: next = selected
                        case let .connect(input):
                            _ = try await captured.setPrivatePhoneProvider(memberID: memberID, lineID: lineID,
                                expectedConnectionID: line?.calling?.connectionID, input: input)
                            next = .line(lineID)
                        case .remove:
                            guard line != nil else { throw BasstokTransportError.invalidResponse }
                            _ = try await captured.setPrivatePhoneProvider(memberID: memberID, lineID: lineID,
                                expectedConnectionID: line?.calling?.connectionID, input: nil)
                            next = .line(lineID)
                        case let .faxReceiving(connectionID, enabled):
                            guard line != nil else { throw BasstokTransportError.invalidResponse }
                            try await captured.setPrivatePhoneFaxReceiving(memberID: memberID, lineID: lineID,
                                connectionID: connectionID, enabled: enabled)
                            next = .line(lineID)
                        }
                        return try await captured.privatePhoneSetup(memberID: memberID, selection: next)
                    }
                    guard generation == admitted, context == StatusContext(state), !Task.isCancelled else { return }
                    privateSetup = result
                    selection = result.line.map { .line($0.id) } ?? .newLine
                }
                guard generation == admitted, context == StatusContext(state), !Task.isCancelled else { return }
                statusContext = context
                if !permitsConnection(in: state) { clearDraft() }
            } catch is CancellationError {
                // Navigation/session cancellation has no service outcome to report.
            } catch {
                guard generation == admitted, context == StatusContext(state), !Task.isCancelled else { return }
                switch action {
                case .load:
                    if !isTemporaryPhoneReadFailure(error) { calling = nil; privateSetup = nil; statusContext = nil; clearDraft() }
                    failure = .statusUnavailable
                case .connect, .remove, .faxReceiving: clearDraft(); failure = .changeUnconfirmed
                }
            }
        }
    }
}

// Pure Section content: the containing Form/List owns lifecycle and dialogs.
struct EnterprisePhoneSetupSections: View {
    @Environment(AppState.self) private var state
    @Bindable var setup: EnterprisePhoneSetupState
    @FocusState private var realmFocused: Bool

    @ViewBuilder var body: some View {
        Section {
            Text(localized("Use your own provider for calls and compatible fax service."))
            if let requestedChat = setup.requestedChat {
                LabeledContent(localized("Shared service"), value:
                    state.chats.first(where: { $0.id == requestedChat }).map { state.chatTitle($0) }
                        ?? localized("Selected conversation"))
            }
        } header: {
            Text(localized("Enterprise — Your own provider")).textCase(nil)
        } footer: {
            Text(localized(setup.requestedChat == nil ? "Calls and faxes stay in your private history." :
                "People in this conversation share its calling and fax history. Only an Admin who participates can change the provider."))
        }

        Section {
            if let failure = setup.failure {
                Text(failure.message).foregroundStyle(.red)
                    .accessibilityIdentifier(failure == .statusUnavailable ? "enterprise-status-error" : "enterprise-change-error")
            }
            if setup.hasCurrentStatus(in: state) {
                LabeledContent(localized("Enterprise"), value: setup.enterpriseStatus)
                Text(setup.statusText).foregroundStyle(.secondary)
                if let checked = setup.planCheckedAtMs {
                    LabeledContent(localized("Plan last checked")) {
                        Text(Date(timeIntervalSince1970: Double(checked) / 1_000), style: .date)
                    }
                }
                if setup.requestedChat == nil ? state.member?.systemLabels.contains(.manager) != true : !setup.canManage(in: state) {
                    Text(localized("An Admin needs to set up this service. A subscription does not make you an Admin."))
                } else if !setup.permitsConnection(in: state) {
                    Text(localized("An active Enterprise plan is required to connect your provider."))
                        .accessibilityIdentifier("enterprise-eligibility")
                }
                if setup.connectionID != nil {
                    LabeledContent(localized("Fax sending"), value: setup.faxSendingStatus)
                    Text(localized("Fax delivery depends on your provider and the receiving fax machine."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(state.phonePushStatus).foregroundStyle(.secondary)
                    Text(localized("A connected provider does not confirm incoming calls will reach this device while the app is closed."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(localized("Enable call notifications")) {
                        Task { await state.enablePhonePush() }
                    }
                    .disabled(state.phonePushRegistering || setup.busy || !setup.permitsUse)
                    if setup.canManage(in: state), let connectionID = setup.connectionID {
                        Button(localized(setup.faxReceivingEnabled ? "Turn off fax receiving" : "Set up fax receiving")) {
                            if setup.faxReceivingEnabled {
                                setup.perform(.faxReceiving(connectionID: connectionID, enabled: false), in: state)
                            } else { setup.confirmsFax = true }
                        }
                        .disabled(setup.busy || (!setup.faxReceivingEnabled && (!setup.permitsUse || !setup.faxReceivingSupported)))
                        Text(localized(setup.faxReceivingEnabled ?
                            "Incoming calls on this line are answered as faxes instead of ringing devices." :
                            "Use a dedicated line for fax receiving. Your provider must support compatible fax calls."))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(localized("Disconnect provider"), role: .destructive) { setup.confirmsDisconnect = true }
                            .disabled(setup.busy)
                    }
                }
            }
            Button(localized("Refresh status")) { setup.perform(.load, in: state) }
                .disabled(setup.busy)
                .accessibilityIdentifier("enterprise-refresh")
        }

        if setup.hasCurrentStatus(in: state), setup.requestedChat == nil, let privateSetup = setup.privateSetup, !privateSetup.lines.isEmpty {
            Section {
                if !privateSetup.callingLines.isEmpty {
                    Picker("Calling line", selection: Binding(get: { setup.selection }, set: { setup.selection = $0; setup.perform(.load, in: state) })) {
                        Text("New calling line").tag(PrivatePhoneSetupSelection.newLine)
                        ForEach(privateSetup.callingLines) { line in
                            Text(line.calling?.address ?? localized("Disconnected line")).tag(PrivatePhoneSetupSelection.line(line.id))
                        }
                    }
                    .disabled(setup.busy).accessibilityIdentifier("enterprise-private-line")
                }
                if privateSetup.lines.contains(where: { $0.texting != nil }) {
                    Text("Lines with text service are unchanged. Use a separate calling line here.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }

        if !setup.busy && setup.failure == nil && setup.permitsConnection(in: state) {
            Section {
                LabeledContent(localized("Server")) {
                    TextField(localized("Required"), text: $setup.registrar)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel(localized("SIP server"))
                        .accessibilityIdentifier("enterprise-server")
                }
                LabeledContent(localized("Username")) {
                    TextField(localized("Required"), text: $setup.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel(localized("SIP username"))
                        .accessibilityIdentifier("enterprise-username")
                }
                LabeledContent(localized("Password")) {
                    SecureField(localized("Required"), text: $setup.password)
                        .accessibilityLabel(localized("SIP password"))
                        .accessibilityIdentifier("enterprise-password")
                }
                DisclosureGroup(localized("Connection details")) {
                    LabeledContent(localized("TLS port")) {
                        TextField("5061", text: $setup.port).keyboardType(.numberPad)
                            .accessibilityLabel(localized("TLS port"))
                    }
                    LabeledContent(localized("Realm")) {
                        TextField(localized("Optional"), text: $setup.realm)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($realmFocused)
                            .accessibilityIdentifier("enterprise-realm")
                    }
                    // The native AX field includes the label's row bounds.
                    // A tap anywhere in those bounds must focus the real editor.
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { realmFocused = true })
                    Text(localized("Use port 5061 and leave the realm blank unless your provider specifies otherwise."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(localized(setup.connectionID == nil ? "Connect provider" : "Replace provider")) {
                    if setup.connectionID == nil { setup.connect(in: state) } else { setup.confirmsReplacement = true }
                }
                .disabled(setup.busy || !setup.permitsConnection(in: state) || setup.registrar.isEmpty || setup.username.isEmpty || setup.password.isEmpty || (UInt16(setup.port) ?? 0) == 0)
                .accessibilityIdentifier("enterprise-connect")
            } footer: {
                Text(localized("Get the server, username and password from your provider. Connecting does not buy a number or change your provider settings. Provider charges are separate."))
            }
            Section {
                DisclosureGroup(localized("Provider compatibility")) {
                    Text(localized("Your provider must accept direct SIP registration over TLS and encrypted SRTP audio with SDES. Use numbers and destinations already authorized by your provider. Incoming fax requires compatible direct T.38 offers; outgoing fax uses G.711 audio. Compatibility must be tested separately."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }

        Section {
            DisclosureGroup(localized("Plan details")) {
                Text(localized(setup.requestedChat == nil ?
                    "If Enterprise expires or is revoked, new use of your provider stops. Your private history stays available, and you can disconnect the provider. Canceling renewal keeps access until the verified end date." :
                    "If Enterprise expires or is revoked, new use of your provider stops. Your Chat history stays available, and an Admin can disconnect the provider. Canceling renewal keeps access until the verified end date."))
            }
        }
    }
}

struct EnterprisePhoneSetupDialogs: ViewModifier {
    @Environment(AppState.self) private var state
    @Bindable var setup: EnterprisePhoneSetupState

    func body(content: Self.Content) -> some View {
        content
        .confirmationDialog(localized("Disconnect this provider?"), isPresented: $setup.confirmsDisconnect) {
            Button(localized("Disconnect provider"), role: .destructive) { setup.perform(.remove, in: state) }
        } message: {
            Text(localized(setup.requestedChat == nil ?
                "Calls using this provider end. Your private history stays available. This does not cancel your provider account or subscription." :
                "Calls using this provider end. Your Chat history stays available. This does not cancel your provider account or subscription."))
        }
        .confirmationDialog(localized("Receive faxes on this line?"), isPresented: $setup.confirmsFax) {
            Button(localized("Turn on fax receiving")) {
                if let connectionID = setup.connectionID {
                    setup.perform(.faxReceiving(connectionID: connectionID, enabled: true), in: state)
                }
            }
        } message: {
            Text(localized("New incoming calls will be answered as faxes instead of ringing your devices. Use a dedicated fax line. Provider support and charges apply."))
        }
        .confirmationDialog(localized("Replace this provider?"), isPresented: $setup.confirmsReplacement) {
            Button(localized("Replace provider"), role: .destructive) { setup.connect(in: state) }
        } message: {
            Text(localized("Calls using the current connection end. Check the new provider’s details before continuing."))
        }
    }
}

struct EnterprisePhoneSetupView: View {
    private struct ReadIdentity: Equatable {
        let authorizationID: UUID
        let scope: PersonalPresentation.Scope
        let chat: ChatLocator?
        let active: Bool
    }
    private let requestedChat: ChatLocator?
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var setup: EnterprisePhoneSetupState

    init(chatID: ChatLocator? = nil) {
        requestedChat = chatID
        _setup = State(initialValue: EnterprisePhoneSetupState(chatID: chatID))
    }

    var body: some View {
        Form {
            if setup.requestedChat == requestedChat { EnterprisePhoneSetupSections(setup: setup) }
            else { ProgressView().accessibilityLabel(localized("Loading…")) }
        }
            .scrollDismissesKeyboard(.interactively)
            .modifier(EnterprisePhoneSetupDialogs(setup: setup))
            .navigationTitle(localized("Enterprise"))
            .navigationBarTitleDisplayMode(.inline)
            .task(id: ReadIdentity(authorizationID: state.sessionAuthorizationContextID,
                scope: state.personalPresentationScope, chat: requestedChat, active: scenePhase == .active)) {
                setup.reset()
                setup = EnterprisePhoneSetupState(chatID: requestedChat)
                if scenePhase == .active { setup.perform(.load, in: state) }
            }
            .onDisappear { setup.reset() }
    }
}
