import SwiftUI


func managedTextReadiness(_ state: ManagedSMSState.State) -> String {
    switch state {
    case .notConfigured: localized("Basstok text sending hasn’t been configured.")
    case .paidPlanRequired: localized("View Paid Plan for more SMS.")
    case .providerSetup: localized("The sending service still needs to finish enabling text messages.")
    case .limitReached: localized("A sending limit has been reached. Try again later.")
    case .unavailable: localized("Text sending couldn’t be checked. Try again before sending.")
    case .ready: localized("Ready to submit. Delivery depends on the destination and mobile network.")
    }
}

private func externalSMSStatus(_ status: ExternalSMSRecord.Receipt.Status) -> String {
    switch status {
    case .received: localized("Received")
    case .unconfirmed: localized("Sending unconfirmed. Check with the recipient before starting another text.")
    case .accepted: localized("Sending")
    case .sent: localized("Sent")
    case .delivered: localized("Delivered")
    case .failed: localized("Delivery failed")
    }
}

struct PersonalTextReceiptView: View {
    private struct ReadIdentity: Equatable {
        let scope: PrivatePhoneScope?
        let recordID: String
        let visible: Bool
    }
    let recordID: String
    var embedded = false
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var history = PhoneHistoryWindow<ExternalSMSRecord>()
    @State private var compose = false
    @State private var composer = ExternalSMSComposer()
    @State private var visible = false
    private var scope: PrivatePhoneScope? { state.showsPrivatePhoneActivity ? state.phoneActivityPrivateScope : nil }
    private var record: ExternalSMSRecord? { history.items(in: scope).first { $0.id == recordID } }
    private var composeTitle: String {
        !composer.isEditing || !composer.text.isEmpty ? localized("Review text message") : localized("New text message")
    }

    var body: some View {
        Group {
            if embedded {
                receipt.sheet(isPresented: $compose) {
                    NavigationStack {
                        PersonalTextComposerView(composer: composer, closeWorkspace: { composer.clear(); compose = false })
                    }
                }
            } else {
                NavigationStack {
                    receipt.navigationDestination(isPresented: $compose) {
                        PersonalTextComposerView(composer: composer, closeWorkspace: { dismiss() })
                    }
                }
            }
        }
        .onChange(of: compose) { _, showing in if !showing { Task { await load() } } }
        .onAppear { visible = true }
        .onDisappear {
            visible = false; history.cancel()
            if !compose { history.clear(); composer.clear() }
        }
    }

    private var receipt: some View {
        List {
                if let scope {
                    if history.busy && record == nil { ProgressView() }
                    if history.failed && history.scope == scope {
                        Section {
                            Text(localized("Couldn’t load SMS."))
                            Button(localized("Try again")) { Task { await load() } }
                        }
                    }
                    if let record {
                        VStack(alignment: .leading, spacing: 6) {
                            let incoming = record.sms.direction == .incoming
                            Text(verbatim: PhoneCall.displayNumber(incoming ? record.sms.from : record.sms.to))
                                .font(.headline)
                            Text(localized(incoming ? "Received SMS" : "Outgoing SMS"))
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: record.sms.text).textSelection(.enabled)
                            Text(externalSMSStatus(record.sms.status)).font(.caption).foregroundStyle(.secondary)
                            if let date = record.createdAt.basstokDate {
                                Text(date.basstokRelativeText)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .id(record.id)
                        .accessibilityIdentifier("phone-text-\(record.id)")
                    }
                } else {
                    EmptyCollectionView(title: localized("SMS unavailable"), systemImage: "phone.bubble")
                }
            }
            .overlay {
                if let scope, history.loaded, history.scope == scope, !history.busy, !history.failed,
                   record == nil {
                    EmptyCollectionView(title: localized("SMS unavailable"), systemImage: "phone.bubble")
                }
            }
            .navigationTitle(localized("Text messages"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded && !compose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Done")) { dismiss() }.accessibilityIdentifier("phone-texts-close")
                    }
                }
                if !compose {
                    ToolbarItem(placement: .primaryAction) {
                        Button(composeTitle, systemImage: "square.and.pencil") { compose = true }
                            .disabled(scope == nil).accessibilityIdentifier("phone-texts-compose")
                    }
                }
            }
            .refreshable { await load() }
            .task(id: ReadIdentity(scope: scope, recordID: recordID, visible: visible)) {
                guard visible else { return }
                history.clear(); await load()
            }
            .onChange(of: scope) { compose = false; composer.select(scope); history.clear() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, visible { Task { await load() } }
                else { history.cancel() }
            }
    }

    private func load() async {
        guard visible, scenePhase == .active, let current = scope else { return }
        let target = recordID
        await history.load(in: current,
            stillCurrent: { visible && scenePhase == .active && current == scope && target == recordID }) { _, _ in
            try await state.withPhoneAuthorization { api in
                PhoneHistoryPage(items: [try await api.externalSMSText(id: target, owner: current.owner)])
            }
        }
    }
}

struct PersonalTextComposerView: View {
    private enum Field: Hashable { case recipient, body }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var composer: ExternalSMSComposer
    @State private var operation: Task<Void, Never>?
    @State private var sending = ExternalSMSSendingOptions()
    @State private var confirmsClose = false
    @State private var confirmsRetry = false
    @State private var textTooLong = false
    @State private var showsPlan = false
    private let retainsDraft: Bool
    private let closeWorkspace: (() -> Void)?
    @FocusState private var editing: Field?
    private var scope: PrivatePhoneScope? { state.showsPrivatePhoneActivity ? state.phoneActivityPrivateScope : nil }

    init(recipient: String = "", lineID: String? = nil, composer: ExternalSMSComposer? = nil,
         closeWorkspace: (() -> Void)? = nil) {
        _composer = State(initialValue: composer ?? ExternalSMSComposer(recipient: recipient, lineID: lineID))
        retainsDraft = composer != nil
        self.closeWorkspace = closeWorkspace
    }

    var body: some View {
        @Bindable var composer = composer
        List {
            Section {
                PhoneRecipientEntry(recipient: $composer.recipient,
                    focus: $editing, recipientFocus: .recipient, enabled: composer.isEditing && !sending.busy)
                    .id(state.sessionAuthorizationContextID)
                senderRow
            } footer: {
                sendingNotes
            }
            if case let .recorded(_, record) = composer.submission {
                Section { Text(externalSMSStatus(record.sms.status)).accessibilityIdentifier("personal-text-status") }
            }
            if let failure = composer.failure {
                Section { Text(localized(failure)).accessibilityIdentifier("personal-text-error") }
            }
            if composer.exactRetry != nil {
                Section {
                    Button(localized("Retry same text")) { confirmsRetry = true }
                        .disabled(composer.busy || scope == nil).accessibilityIdentifier("personal-text-retry")
                } footer: {
                    Text(localized("A recorded request is not sent again."))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemBackground))
        .scrollDismissesKeyboard(.interactively)
        // Match Messages' bottom input. MessageUI itself would send through
        // Apple's service, so the existing owner-authorized send stays here.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if textTooLong || composer.text.unicodeScalars.count > 1600 {
                    Text(localized("Use a shorter SMS message.")).font(.footnote).foregroundStyle(.red)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    TextField(localized("Text message"), text: Binding(get: { composer.text }, set: { value in
                        guard value.utf8.count <= 6400 else { textTooLong = true; return }
                        textTooLong = false
                        composer.text = value
                    }), axis: .vertical)
                    .lineLimit(1...6).textFieldStyle(.plain)
                    .padding(.horizontal, 12).padding(.vertical, 10).frame(minHeight: 44)
                    .disabled(!composer.isEditing).focused($editing, equals: .body)
                    .accessibilityLabel(localized("SMS message")).accessibilityIdentifier("personal-text-body")
                    if composer.isEditing {
                        Button(action: { send() }) {
                            Image(systemName: "arrow.up.circle.fill").font(.title2)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless).tint(.green)
                        .accessibilityLabel(localized("Send"))
                        .disabled(!composer.canSend || textTooLong || !sending.canSend(lineID: composer.lineID, in: scope))
                        .accessibilityIdentifier("personal-text-send")
                    }
                }
                .background(.background, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal).padding(.vertical, 8).background(.bar)
        }
        .navigationTitle(localized("New text message"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(closeWorkspace != nil)
        .toolbar {
            ToolbarItem(placement: composer.isEditing ? .cancellationAction : .confirmationAction) {
                Button(localized(composer.isEditing ? "Cancel" : "Done")) {
                    if composer.busy || composer.exactRetry != nil || composer.isEditing && !composer.text.isEmpty {
                        confirmsClose = true
                    } else { close() }
                }
                .accessibilityIdentifier("personal-text-close")
            }
        }
        .interactiveDismissDisabled(composer.busy || composer.exactRetry != nil || !composer.text.isEmpty)
        .navigationDestination(isPresented: $showsPlan) {
            AccountPlanView()
        }
        .confirmationDialog(localized("Close this SMS?"), isPresented: $confirmsClose, titleVisibility: .visible) {
            Button(localized("Close"), role: .destructive, action: close)
        } message: {
            Text(localized(composer.isEditing ? "Your unsent text will be discarded." :
                "Sending may already have started. Check SMS or ask the recipient before sending another text."))
        }
        .confirmationDialog(localized("Retry the original request?"), isPresented: $confirmsRetry, titleVisibility: .visible) {
            Button(localized("Retry same text")) { send(retry: true) }
        } message: {
            Text(localized("If the original request never reached Basstok, retry may send it. A recorded request is not sent again."))
        }
        .task(id: scope) {
            guard let current = scope else { composer.clear(); return }
            composer.select(current)
            await refreshAvailability()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshAvailability() } }
        }
        .onChange(of: scope) {
            composer.clear(); sending.clear()
            operation?.cancel(); confirmsRetry = false; showsPlan = false; close()
        }
        .onDisappear {
            guard !showsPlan else { return }
            operation?.cancel()
            if !retainsDraft { composer.clear() }
            sending.clear(); confirmsRetry = false
        }
    }

    // Match Messages' adjacent From label
    // and selected line; the actual Basstok sender and exact line stay explicit.
    private var senderRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(localized("From") + ":").foregroundStyle(.secondary)
                .accessibilityIdentifier("personal-text-sender-label")
            if case let .recorded(_, record) = composer.submission {
                Text(verbatim: PhoneCall.displayNumber(record.sms.from))
                    .accessibilityIdentifier("personal-text-sender-value")
            } else if composer.isEditing && (!sending.lines.isEmpty || composer.lineID != nil) {
                Menu {
                    Picker(localized("From"), selection: Binding(get: { composer.lineID }, set: { composer.selectLine($0) })) {
                        Text(verbatim: PhoneCall.displayNumber(sending.managed?.sender ?? localized("Basstok"))).tag(String?.none)
                        ForEach(sending.lines) { line in
                            Text(verbatim: PhoneCall.displayNumber(line.texting?.number ?? "")).tag(Optional(line.id))
                        }
                        if let lineID = composer.lineID, !sending.lines.contains(where: { $0.id == lineID }) {
                            Text(localized("Selected text service unavailable")).tag(Optional(lineID))
                        }
                    }
                } label: {
                    Text(verbatim: senderTitle)
                }
                .menuIndicator(.visible).disabled(sending.busy)
                .accessibilityIdentifier("personal-text-sender")
            } else if composer.isEditing {
                Text(verbatim: senderTitle).accessibilityIdentifier("personal-text-sender-value")
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 28)
    }

    private var senderTitle: String {
        if let lineID = composer.lineID {
            guard let line = sending.lines.first(where: { $0.id == lineID }) else {
                return localized("Selected text service unavailable")
            }
            return PhoneCall.displayNumber(line.texting?.number ?? "")
        }
        return PhoneCall.displayNumber(sending.managed?.sender ?? localized("Basstok"))
    }

    private var sendingNotes: some View {
        VStack(alignment: .leading, spacing: 4) {
            if composer.isEditing, composer.lineID == nil, let availability = sending.managed, availability.sender != nil {
                Text(localized(availability.repliesSupported ? "Replies arrive in Messages." :
                    "Replies to this sender don’t reach your account."))
            }
            if composer.isEditing, composer.lineID == nil, let availability = sending.managed,
               let allowance = availability.allowanceDescription {
                HStack(alignment: .firstTextBaseline) {
                    Text(allowance).monospacedDigit().accessibilityIdentifier("personal-text-allowance")
                    if BasstokDistribution.includesPaidOffer, availability.messagesAvailable == 0 {
                        Button(localized("Plan")) { editing = nil; showsPlan = true }
                            .buttonStyle(.borderless).foregroundStyle(.tint)
                            .accessibilityIdentifier("personal-text-view-plan")
                    }
                }
            }
            if !composer.isEditing {
                if composer.exactRetry != nil {
                    Text(localized("Checking the sending service does not retry this SMS or confirm delivery."))
                }
            } else if composer.lineID == nil {
                if let availability = sending.managed {
                    if availability.state != .ready &&
                       !(availability.state == .paidPlanRequired && availability.messagesAvailable == 0) {
                        Text(managedTextReadiness(availability.state))
                            .accessibilityIdentifier("personal-text-readiness")
                    }
                } else {
                    Text(localized("Text sending couldn’t be checked. Try again before sending."))
                        .accessibilityIdentifier("personal-text-readiness")
                }
            } else if !sending.canSend(lineID: composer.lineID, in: scope) {
                Text(localized("The selected text service is unavailable. Try again or explicitly choose another sender."))
            }
            if sending.linesUnavailable {
                Text(localized("Connected text services couldn’t be checked."))
            }
            if composer.exactRetry != nil || composer.isEditing && needsSendingStatusRetry {
                Button(localized(composer.isEditing ? "Try again" : "Check sending service")) {
                    Task { await refreshAvailability() }
                }
                .buttonStyle(.borderless).foregroundStyle(.tint)
                .disabled(sending.busy || composer.busy || scope == nil)
                .accessibilityIdentifier("personal-text-refresh-status")
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("personal-text-sending-notes")
    }

    private var needsSendingStatusRetry: Bool {
        guard !sending.busy else { return false }
        if sending.linesUnavailable { return true }
        if composer.lineID == nil {
            guard let availability = sending.managed else { return true }
            return availability.state != .ready &&
                !(availability.state == .paidPlanRequired && availability.messagesAvailable == 0)
        }
        return !sending.canSend(lineID: composer.lineID, in: scope)
    }

    private func close() {
        if let closeWorkspace { closeWorkspace() } else { dismiss() }
    }

    private func refreshAvailability() async {
        guard let current = scope, !composer.busy else { return }
        await sending.load(in: current, stillCurrent: { current == scope },
            readLines: { try await state.withPhoneAuthorization { try await $0.privatePhoneLines() } },
            readManaged: { try await state.withPhoneAuthorization { try await $0.managedSMS() } })
    }

    private func send(retry: Bool = false) {
        guard let current = scope, operation == nil || !composer.busy else { return }
        guard retry || sending.canSend(lineID: composer.lineID, in: current) else { return }
        editing = nil
        operation = Task {
            await composer.send(in: current, retry: retry, stillCurrent: { current == scope }) { attempt in
                try await state.withPhoneAuthorization { api in try await api.submitExternalSMS(attempt, owner: current.owner) }
            }
        }
    }
}
