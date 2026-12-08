import SwiftUI
import UIKit

struct PhoneNumberEdit {
    static let separators = " ()-.\u{00a0}\u{202f}"
    let number: String
    let display: String
    let selection: NSRange

    init(_ value: String, selection: NSRange, editing: Bool = false, defaultRegion: String? = nil, annotateTrunk: Bool = false) {
        number = String(value.filter { !Self.separators.contains($0) })
        if let defaultRegion {
            let presentation = PhoneDialNumber(number, defaultRegion: defaultRegion)
            display = annotateTrunk ? presentation.annotatedDisplay : presentation.display
        }
        else { display = PhoneCall.displayNumber(number, editing: editing) }
        let start = min(selection.location, value.utf16.count)
        let length = min(selection.length, value.utf16.count - start)
        let before = (value as NSString).substring(to: start).filter { !Self.separators.contains($0) }.count
        let selected = (value as NSString).substring(with: NSRange(location: start, length: length))
            .filter { !Self.separators.contains($0) }.count
        let formatted = display
        func offset(_ count: Int) -> Int {
            guard count > 0 else { return 0 }
            var seen = 0
            for (index, character) in formatted.enumerated() where !Self.separators.contains(character) {
                seen += 1
                if seen == count { return index + 1 }
            }
            return formatted.utf16.count
        }
        var formattedStart = offset(before)
        if selected > 0 || (start > 0 && Self.separators.contains((value as NSString).substring(with: NSRange(location: start - 1, length: 1)))) {
            while formattedStart < formatted.utf16.count,
                  Self.separators.contains((formatted as NSString).substring(with: NSRange(location: formattedStart, length: 1))) {
                formattedStart += 1
            }
        }
        self.selection = NSRange(location: formattedStart, length: max(0, offset(before + selected) - formattedStart))
    }
}

struct PhoneNumberEntry: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let identifier: String
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    @ScaledMetric(relativeTo: .body) private var fontSize = 17
    @ScaledMetric(relativeTo: .title) private var prominentFontSize = 28

    private var entryFontSize: CGFloat { prominent ? prominentFontSize : fontSize }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.keyboardType = .phonePad
        field.textContentType = .telephoneNumber
        field.textAlignment = .left
        field.semanticContentAttribute = .forceLeftToRight
        field.font = .systemFont(ofSize: entryFontSize)
        field.adjustsFontForContentSizeCategory = true
        field.adjustsFontSizeToFitWidth = true
        field.borderStyle = .none
        field.autocorrectionType = .no
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.accessibilityLabel = localized("Phone number")
        field.accessibilityIdentifier = identifier
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        let display = PhoneCall.displayNumber(text, editing: true)
        if field.text != display { field.text = display }
        field.font = .systemFont(ofSize: entryFontSize)
        field.placeholder = placeholder
        field.minimumFontSize = entryFontSize * (prominent ? 0.35 : 0.5)
        field.isEnabled = enabled
        field.clearButtonMode = enabled ? .whileEditing : .never
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width,
               height: max(44, ceil(uiView.font?.lineHeight ?? 0) + 12))
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func changed(_ field: UITextField) {
            let value = String((field.text ?? "").prefix(64))
            let selection = field.selectedTextRange.map {
                NSRange(location: field.offset(from: field.beginningOfDocument, to: $0.start),
                        length: field.offset(from: $0.start, to: $0.end))
            } ?? NSRange(location: value.utf16.count, length: 0)
            let edit = PhoneNumberEdit(value, selection: selection, editing: true)
            if field.text != edit.display {
                field.text = edit.display
                if let start = field.position(from: field.beginningOfDocument, offset: edit.selection.location),
                   let end = field.position(from: start, offset: edit.selection.length) {
                    field.selectedTextRange = field.textRange(from: start, to: end)
                }
            }
            text.wrappedValue = edit.number
        }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            let current = textField.text ?? ""
            guard let selection = Range(range, in: current) else { return false }
            let updated = current.replacingCharacters(in: selection, with: string)
            guard updated.utf8.count <= 64,
                  updated.allSatisfy({ ("0123456789+" + PhoneNumberEdit.separators).contains($0) }) else { return false }
            if string.isEmpty, range.length == 1, range.location > 0,
               PhoneNumberEdit.separators.contains((current as NSString).substring(with: range)) {
                var start = range.location
                let value = current as NSString
                while start > 0, PhoneNumberEdit.separators.contains(value.substring(with: NSRange(location: start - 1, length: 1))) { start -= 1 }
                if start > 0 { start -= 1 }
                textField.text = value.replacingCharacters(in: NSRange(location: start, length: range.location + 1 - start), with: "")
                if let caret = textField.position(from: textField.beginningOfDocument, offset: start) {
                    textField.selectedTextRange = textField.textRange(from: caret, to: caret)
                }
                changed(textField)
                return false
            }
            return true
        }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            text.wrappedValue = ""
            return true
        }
    }
}

struct PhoneNumberText: View {
    let number: String

    var body: some View {
        Text(verbatim: PhoneCall.displayNumber(number))
            .contextMenu {
                Button(localized("Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = number }
            }
            .accessibilityAction(named: Text(localized("Copy"))) { UIPasteboard.general.string = number }
    }
}

struct AccountPhoneSection: View {
    private enum PresentedAction { case load, request(PhoneVerificationChannel), complete }
    @Environment(\.dismiss) private var dismiss
    enum Purpose {
        case account
        case replacement(allowVoiceConsent: Bool)
        case callerID(String)
    }
    let perform: @MainActor (MemberPhoneAction) async throws -> MemberPhone
    var required = false
    var purpose: Purpose = .account
    var onCallerIDVerified: (@MainActor () async -> Void)? = nil
    @State private var status: MemberPhone?
    @State private var number = ""
    @State private var code = ""
    @State private var error: String?
    @State private var busy = true
    @State private var presentedAction: PresentedAction = .load
    @State private var operation: Task<Void, Never>?
    @State private var callerIDPendingID: String?
    @State private var callerIDCompleted = false
    @FocusState private var codeFocused: Bool

    private var callerIDNumber: String? {
        if case let .callerID(number) = purpose { return number }
        return nil
    }
    private var replacingNumber: Bool {
        if case .replacement = purpose { return true }
        return false
    }
    private var allowsVoiceConsent: Bool {
        if case let .replacement(allowed) = purpose { return allowed }
        return true
    }

    var body: some View {
        Group {
            if replacingNumber {
                fields
            } else {
                VStack(alignment: .leading, spacing: 16) { fields }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textFieldStyle(.plain)
        .alert(localized("Phone verification"), isPresented: Binding(
            get: { required && error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button(localized("OK"), role: .cancel) {}
            Button(localized("Refresh status")) { submit(.load) }
        } message: {
            Text(error ?? "")
        }
        .task { await run(.load) }
        .onDisappear {
            operation?.cancel()
            operation = nil
            code = ""
        }
    }

    @ViewBuilder private var fields: some View {
        if busy, status == nil { ProgressView().accessibilityLabel(localized("Loading phone status")) }
        if let error, !required {
            Text(error).font(.subheadline).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("phone-error")
            Button(localized("Refresh status")) { submit(.load) }
                .buttonStyle(.borderless).disabled(busy)
        }
        if let status {
            if !required, callerIDNumber == nil, !replacingNumber {
                Text(localized("Your number isn’t published.")).foregroundStyle(.secondary)
            }
            if let verified = status.verifiedPhone, !replacingNumber {
                PhoneNumberText(number: verified.phoneNumber)
                    .font(.headline).accessibilityIdentifier("phone-verified-number")
                if callerIDNumber == nil { Text(localized("Phone verified")).foregroundStyle(.secondary) }
            }
            if let pending = displayedPending(in: status) {
                if callerIDNumber == nil {
                    PhoneNumberText(number: pending.phoneNumber).accessibilityIdentifier("phone-pending-number")
                }
                Text(localized(pending.channel == .whatsapp ? "Enter the code from WhatsApp." : "Enter the code from your text messages."))
                TextField(localized("Verification code"), text: Binding(get: { code }, set: { value in
                    guard MemberPhone.validCodeInput(value) else { return }
                    code = value
                    if MemberPhone.automaticallyCompletesCode(value) { submit(.complete(pending.verificationId, value)) }
                }))
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .focused($codeFocused)
                    .onAppear { codeFocused = true }
                    .disabled(busy).accessibilityIdentifier("phone-code")
                Button { submit(.complete(pending.verificationId, code)) } label: {
                    actionLabel(localized("Continue"), isRunning: completing)
                }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(busy || !MemberPhone.validCode(code))
                    .accessibilityIdentifier("phone-complete")
                if canRequest(in: status) {
                    DisclosureGroup(localized("Send a new code")) { requestFields }
                }
            } else if callerIDCompleted {
                ProgressView()
            } else if canRequest(in: status) {
                if replacingNumber {
                    Section { numberField } footer: { contactDisclosure }
                    Section { deliveryChoices } footer: { voiceDisclosure }
                } else { requestFields }
            } else if status.verifiedPhone == nil || callerIDNumber != nil || replacingNumber {
                Text(localized(status.allowedCountries.isEmpty
                    ? "Phone verification is unavailable for this account."
                    : "Phone verification is temporarily unavailable."))
                    .accessibilityIdentifier("phone-unavailable")
            }
        }
    }

    private var requestFields: some View {
        Group {
            if callerIDNumber != nil {
                Text(localized("Verifying also allows Basstok to show this number on voice calls where supported."))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("caller-id-sms-consent")
                sendButton(.sms).accessibilityIdentifier("phone-request")
            } else {
                numberField
                contactDisclosure
                voiceDisclosure
                deliveryChoices
            }
        }
    }

    private var numberField: some View {
        PhoneNumberEntry(text: $number, placeholder: localized("Phone number"), identifier: "phone-number")
            .onChange(of: number) { _, value in number = String(value.prefix(64)) }
            .disabled(busy).accessibilityIdentifier("phone-number")
    }

    private var contactDisclosure: some View {
        Text(localized("People who know your number can find, message and call you in Basstok."))
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("phone-contact-disclosure")
    }

    @ViewBuilder private var voiceDisclosure: some View {
        if status?.channels.contains(.sms) == true, allowsVoiceConsent {
            Text(localized("Verifying also allows Basstok to show this number on voice calls where supported."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var deliveryChoices: some View {
        if let channels = status?.channels, let first = channels.first {
            sendButton(first).accessibilityIdentifier("phone-request")
            if channels.count > 1 {
                DisclosureGroup(localized("Use another way")) {
                    ForEach(channels.dropFirst(), id: \.self) { channel in
                        sendButton(channel).accessibilityIdentifier("phone-request-" + channel.rawValue)
                    }
                }
            }
        }
    }

    private func displayedPending(in status: MemberPhone) -> MemberPhone.Pending? {
        guard let pending = status.pending else { return nil }
        if let callerIDNumber {
            guard pending.verificationId == callerIDPendingID, pending.phoneNumber == callerIDNumber,
                  pending.channel == .sms else { return nil }
        } else if replacingNumber, pending.phoneNumber == status.verifiedPhone?.phoneNumber {
            // A same-number caller-ID challenge is not an account replacement.
            return nil
        }
        return pending
    }

    private func canRequest(in status: MemberPhone) -> Bool {
        guard let callerIDNumber else { return status.canRequest }
        return !callerIDCompleted && status.verifiedPhone?.phoneNumber == callerIDNumber &&
            status.canRequest && status.channels.contains(.sms) && status.acceptsNumber(callerIDNumber)
    }

    @ViewBuilder private func sendButton(_ channel: PhoneVerificationChannel) -> some View {
        let button = Button {
            submit(.request(callerIDNumber ?? number, channel: channel,
                            voiceCallerIDConsent: channel == .sms && allowsVoiceConsent))
        } label: {
            actionLabel(localized(channel == .sms ? "Text me a code" : "Get code with WhatsApp"),
                isRunning: requesting(channel))
        }
        .disabled(busy || (callerIDNumber ?? number).isEmpty)
        if replacingNumber { button } else { button.buttonStyle(.borderedProminent).controlSize(.large) }
    }

    private func actionLabel(_ title: String, isRunning: Bool) -> some View {
        HStack(spacing: 8) {
            if isRunning { ProgressView().accessibilityHidden(true) }
            Text(title)
        }
        .frame(maxWidth: .infinity, minHeight: 22, alignment: replacingNumber ? .leading : .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isRunning ? localized("In progress") : "")
    }

    private var completing: Bool {
        if case .complete = presentedAction { return busy }
        return false
    }

    private func requesting(_ channel: PhoneVerificationChannel) -> Bool {
        if case .request(let activeChannel) = presentedAction { return busy && activeChannel == channel }
        return false
    }

    private func submit(_ value: MemberPhoneAction) {
        guard !busy else { return }
        if case .complete(_, let code) = value, !MemberPhone.validCode(code) { return }
        if let callerIDNumber {
            switch value {
            case let .request(number, channel, consent):
                guard number == callerIDNumber, channel == .sms, consent,
                      let status, canRequest(in: status) else { return }
            case let .complete(id, _):
                guard let status, displayedPending(in: status)?.verificationId == id else { return }
            case .remove: return
            case .load: break
            }
        }
        if case .request(let number, let channel, _) = value {
            guard status?.canRequest == true, status?.channels.contains(channel) == true else { return }
            guard MemberPhone.validNumber(number) else {
                error = localized("Include the country code.")
                return
            }
            if replacingNumber, number == status?.verifiedPhone?.phoneNumber {
                error = localized("This is already your verified number.")
                return
            }
            guard status?.acceptsNumber(number) == true else {
                error = localized("This number isn't supported yet.")
                return
            }
        }
        // Publish feedback before starting the asynchronous network/proof work.
        begin(value)
        error = nil
        codeFocused = false
        code = ""
        operation = Task { await run(value) }
    }

    private func begin(_ value: MemberPhoneAction) {
        busy = true
        switch value {
        case .load, .remove: presentedAction = .load
        case .request(_, let channel, _): presentedAction = .request(channel)
        case .complete: presentedAction = .complete
        }
    }

    private func run(_ value: MemberPhoneAction) async {
        begin(value)
        do {
            let result = try await perform(value)
            try Task.checkCancellation()
            status = result
            code = ""
            if let callerIDNumber {
                if case .request = value, let pending = result.pending, pending.phoneNumber == callerIDNumber,
                   pending.channel == .sms { callerIDPendingID = pending.verificationId }
                if case .complete = value, result.verifiedPhone?.phoneNumber == callerIDNumber, result.pending == nil {
                    callerIDPendingID = nil
                    callerIDCompleted = true
                    await onCallerIDVerified?()
                }
            }
            if replacingNumber, case .complete = value, result.pending == nil,
               let verified = result.verifiedPhone, verified.phoneNumber == number {
                dismiss()
            }
            if let pending = displayedPending(in: result) { number = pending.phoneNumber }
            else if result.verifiedPhone != nil { number = "" }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled {
                self.error = phoneErrorMessage(error)
            }
        }
        if !Task.isCancelled { busy = false }
    }

    private func phoneErrorMessage(_ error: Error) -> String {
        guard let failure = error as? BasstokAPIError else {
            return localized("Phone verification is temporarily unavailable.")
        }
        if failure.status == 429 { return failure.phoneCodeRequestMessage }
        if failure.isCallerIDUnavailable { return localized("Your number is not available for caller ID.") }
        if failure.status >= 500 { return localized("Phone verification is temporarily unavailable.") }
        if failure.code == "invalid_phone_verification" { return localized("Check the phone number or verification code.") }
        let message = failure.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? localized("Phone verification is temporarily unavailable.") : message
    }
}

struct PhoneVerificationView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        NavigationStack {
            Form {
                AccountPhoneSection(perform: state.accountPhone, required: true)
                    .id(state.sessionAuthorizationContextID)
                if BasstokDistribution.includesPaidOffer {
                    Section {
                        NavigationLink(localized("Plan")) { AccountPlanView().id(state.sessionAuthorizationContextID) }
                            .accessibilityIdentifier("account-plan")
                    }
                }
            }
            .navigationTitle(localized("Verify your number"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        NavigationLink(localized("Privacy Policy")) { BasstokPolicyView(policy: .privacy) }
                        NavigationLink(localized("Support")) { BasstokPolicyView(policy: .support) }
                        Button(localized("Remove from this device")) { Task { await state.signOut() } }
                    } label: {
                        MoreActionsLabel(title: localized("More options"))
                    }
                }
            }
            .accessibilityIdentifier("phone-verification-gate")
        }
    }
}

struct InitialPhoneEntryView: View {
    @Environment(AppState.self) private var state
    @State private var busy = false
    @State private var showsRecovery = false

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        PhoneRecoveryFields(busy: $busy, creatingIfNew: true)
                        if !state.isAuthenticated {
                            Button(localized("Join a community")) { state.presentCommunityJoin() }
                                .buttonStyle(.bordered).controlSize(.large)
                                .frame(maxWidth: .infinity)
                                .disabled(busy || state.pendingCreationHostname != nil)
                                .accessibilityIdentifier("initial-community-join")
                        }
                    }
                    .textFieldStyle(.plain).frame(maxWidth: 480)
                    .frame(minHeight: max(0, geometry.size.height - 48), alignment: .topLeading)
                    .padding(24).frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.top, for: .sizeChanges)
                .background(Color(uiColor: .systemBackground))
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        NavigationLink(localized("Terms of use")) { BasstokPolicyView(policy: .terms) }
                        NavigationLink(localized("Privacy Policy")) { BasstokPolicyView(policy: .privacy) }
                        NavigationLink(localized("Support")) { BasstokPolicyView(policy: .support) }
                        if state.hasAccountDeletionReceipt { AccountDeletionStatusButton() }
                    } label: {
                        Image(systemName: "info.circle").accessibilityLabel(localized("Terms and privacy"))
                    }
                    .accessibilityIdentifier("phone-entry-information")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !state.isAuthenticated {
                        Button(localized("Use another way")) { showsRecovery = true }
                            .disabled(busy || state.pendingCreationHostname != nil)
                            .accessibilityIdentifier("alternate-recovery")
                    }
                }
            }
        }
        .accessibilityIdentifier("initial-phone-entry")
        .sheet(isPresented: $showsRecovery, onDismiss: {
            guard !state.isAuthenticated, state.connection?.baseURL.host != "basstok.com" else { return }
            busy = true
            Task {
                await state.connect(to: "https://basstok.com")
                busy = false
            }
        }) {
            AuthenticationView(phoneRecovery: false, selectsAccount: true).noticeAlert(state)
        }
    }
}

struct PhoneEntryTermsView: View {
    @Environment(AppState.self) private var state
    let version: String
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PhoneEntryTermsLinks()
                }
                Section {
                    Button(localized("Agree and continue")) {
                        guard !busy else { return }
                        busy = true
                        Task {
                            await state.acceptCurrentTerms(version: version, confirming: false)
                            busy = false
                        }
                    }
                    .buttonStyle(.borderless)
                    .allowsHitTesting(!busy)
                    .accessibilityIdentifier("phone-entry-accept-terms")
                }
                .listRowBackground(Color.clear)
            }
            .navigationTitle(localized("Terms of use"))
        }
        .accessibilityIdentifier("phone-entry-terms")
    }
}

private struct PhoneEntryTermsLinks: View {
    var body: some View {
        NavigationLink(localized("Terms of use")) { BasstokPolicyView(policy: .terms) }
        NavigationLink(localized("Privacy Policy")) { BasstokPolicyView(policy: .privacy) }
    }
}

struct AccountDeletionStatusButton: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Button(localized("Check deletion status")) { Task { await state.checkAccountDeletionStatus(explicit: true) } }
            .accessibilityIdentifier("check-account-deletion-status")
    }
}

struct InitialAccessView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ScrollView { VStack(spacing: 20) {
            BasstokBrandAvatar(size: 144)
                .accessibilityHidden(false)
                .accessibilityLabel("Basstok")
            if state.initialAccess == .unavailable {
                Text(localized("Couldn’t open Basstok"))
                Text(state.notice?.style == .offline ? localized("Check your connection and try again.") :
                    state.notice?.message ?? localized("Check your connection and try again."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(localized("Try again")) { Task { await state.startUsingBasstok() } }
                    .basstokProminentButton()
                    .accessibilityIdentifier("retry-opening-basstok")
                Button(localized("Accounts")) { state.openAccountChooser() }
                if state.hasAccountDeletionReceipt { AccountDeletionStatusButton() }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }
}

struct CommunityEntryView: View {
    @Environment(AppState.self) private var state
    @State private var address = ""
    @State private var showsOtherAccounts = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(localized("Continue")) { Task { await state.openBasstok() } }
                        .allowsHitTesting(state.phase != .connecting)
                        .accessibilityIdentifier("start-basstok")
                } footer: {
                    Text(localized("Messages, calls and documents."))
                }
                if state.hasAccountDeletionReceipt {
                    Section { AccountDeletionStatusButton() }
                }
                Section {
                    DisclosureGroup(localized("Accounts"), isExpanded: $showsOtherAccounts) {
                        Text(localized("Open your account link to sign in or join a community."))
                        LabeledContent(localized("Address")) {
                            TextField("name.basstok.com", text: $address, axis: .vertical)
                                .textContentType(.URL)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .keyboardType(.URL).submitLabel(.continue)
                                .focused($addressFocused).onSubmit(connect)
                                .lineLimit(1...2)
                                .accessibilityLabel(localized("Basstok address"))
                                .accessibilityIdentifier("community-address")
                        }
                        Button(localized("Continue"), action: connect)
                            .disabled(!canConnect)
                            .allowsHitTesting(state.phase != .connecting)
                            .accessibilityHidden(!canConnect)
                            .accessibilityIdentifier("connect-community")
                    }
                }
                if showsOtherAccounts && !state.recentBasstoks.isEmpty {
                    Section(localized("Your accounts")) {
                        ForEach(state.recentBasstoks, id: \.self) { origin in
                            Button(URL(string: origin)?.host ?? origin) {
                                Task { await state.connect(to: origin) }
                            }
                            .allowsHitTesting(state.phase != .connecting)
                        }
                    }
                }
                if showsOtherAccounts {
                    Section {
                        Button(localized("Add account")) {
                            Task { await state.beginCreation(destination: .account) }
                        }.accessibilityIdentifier("create-basstok")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Basstok")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func connect() {
        Task { await state.connect(to: address) }
    }

    private var canConnect: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct BasstokPickerView: View {
    @Environment(AppState.self) private var state
    var accountsOnly = false
    @State private var address = ""

    var body: some View {
        Form {
            if accountsOnly {
                Section {
                    Text(localized("Separate messages, email and plans. You can use a different phone number."))
                        .fixedSize(horizontal: false, vertical: true)
                        .listRowBackground(Color.clear)
                }
            }
            if !accountsOnly {
                Section {
                    LabeledContent(localized("Address")) {
                        TextField("name.basstok.com", text: $address)
                            .textContentType(.URL).keyboardType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel(localized("Basstok address"))
                            .accessibilityIdentifier("switch-basstok-address")
                    }
                    Button(localized("Open")) { Task { await state.connect(to: address) } }
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if accountsOnly {
                let accounts = state.accountLinks(for: .account)
                if !accounts.isEmpty {
                    Section {
                        ForEach(accounts) { account in
                            Button {
                                Task { await state.connect(to: account.origin, destination: .account) }
                            } label: {
                                Text(account.name).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityIdentifier("account-link-" + account.accountID)
                        }
                    }
                }
            } else {
                Section(localized("Your accounts")) {
                    ForEach(state.recentBasstoks, id: \.self) { origin in
                        Button(URL(string: origin)?.host ?? origin) {
                            Task { await state.connect(to: origin) }
                        }
                    }
                }
            }
            Section {
                Button(localized("Add account")) {
                    Task { await state.beginCreation(destination: state.canAddNamedAccount ? .namedAccount : .account) }
                }.accessibilityIdentifier("create-basstok")
                if accountsOnly && !state.isAuthenticated {
                    Button(localized("Continue")) { Task { await state.openBasstok() } }
                }
            }
        }
        .allowsHitTesting(state.phase != .connecting)
        .navigationTitle(localized("Accounts"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// Decoration never selects a proof source:
// five digits already fill the minimum-length row; a sixth slot appears only
// when that digit exists. UIKit still owns the actual text, caret and selection.
final class PhoneCodeTextField: UITextField {
    private struct DigitLayout: Equatable {
        let value: String
        let pitch: CGFloat
        let font: UIFont
    }
    private let slots = CAShapeLayer()
    private var digitLayout: DigitLayout?
    var focusWhenVisible = false
    var visualSlotCount: Int { max(5, min(6, (text ?? "").count)) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }
    private func configure() {
        keyboardType = .numberPad
        textContentType = .oneTimeCode
        textAlignment = .left
        semanticContentAttribute = .forceLeftToRight
        font = .monospacedDigitSystemFont(ofSize: 17, weight: .regular)
        textColor = .label
        borderStyle = .none
        autocorrectionType = .no
        spellCheckingType = .no
        accessibilityLabel = localized("Verification code")
        accessibilityHint = localized("Enter 5 or 6 digits. Use Continue for a five-digit code.")
        isAccessibilityElement = true
        slots.lineWidth = 1
        layer.insertSublayer(slots, at: 0)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private var slotWidth: CGFloat { max(0, (bounds.width - CGFloat(visualSlotCount - 1) * 8) / CGFloat(visualSlotCount)) }
    private var entryFont: UIFont { font ?? .monospacedDigitSystemFont(ofSize: 17, weight: .regular) }
    private var digitWidth: CGFloat { ("0" as NSString).size(withAttributes: [.font: entryFont]).width }
    override func textRect(forBounds bounds: CGRect) -> CGRect {
        bounds.inset(by: UIEdgeInsets(top: 0, left: max(0, (slotWidth - digitWidth) / 2), bottom: 0, right: 0))
    }
    override func editingRect(forBounds bounds: CGRect) -> CGRect { textRect(forBounds: bounds) }

    func display(_ value: String) {
        guard MemberPhone.validCodeInput(value) else { return }
        if text != value { digitLayout = nil; text = value }
        if value.isEmpty { digitLayout = nil }
        setNeedsLayout()
    }
    func didEditDigits() { digitLayout = nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > CGFloat(visualSlotCount - 1) * 8, bounds.height > 1 else { slots.path = nil; return }
        let path = UIBezierPath()
        for index in 0..<visualSlotCount {
            let cell = CGRect(x: CGFloat(index) * (slotWidth + 8), y: 0,
                width: slotWidth, height: bounds.height).insetBy(dx: 0.5, dy: 0.5)
            path.append(UIBezierPath(roundedRect: cell, cornerRadius: 8))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slots.frame = bounds
        slots.path = path.cgPath
        slots.fillColor = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor
        slots.strokeColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()
        let value = text ?? ""
        guard !value.isEmpty else { digitLayout = nil; return }
        let currentLayout = DigitLayout(value: value, pitch: slotWidth + 8, font: entryFont)
        guard digitLayout != currentLayout else { return }
        // UIKit may normalize attributed text during layout. Reapply digit
        // spacing only when its inputs change, avoiding a layout feedback loop.
        digitLayout = currentLayout
        let styled = NSMutableAttributedString(string: value, attributes: [.font: entryFont,
            .foregroundColor: UIColor.label, .kern: max(0, slotWidth + 8 - digitWidth)])
        styled.addAttribute(.kern, value: 0, range: NSRange(location: styled.length - 1, length: 1))
        let selection = selectedTextRange.map {
            (offset(from: beginningOfDocument, to: $0.start), offset(from: beginningOfDocument, to: $0.end))
        }
        attributedText = styled
        if let selection, let start = position(from: beginningOfDocument, offset: selection.0),
           let end = position(from: beginningOfDocument, offset: selection.1) {
            selectedTextRange = textRange(from: start, to: end)
        }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, focusWhenVisible, isEnabled { becomeFirstResponder() }
    }
}

struct PhoneCodeEntry: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let identifier: String
    @Environment(\.isEnabled) private var enabled
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focused: $focused) }
    func makeUIView(context: Context) -> PhoneCodeTextField {
        let field = PhoneCodeTextField(frame: .zero)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }
    func updateUIView(_ field: PhoneCodeTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.focused = $focused
        if field.font?.pointSize != fontSize { field.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .regular) }
        field.accessibilityIdentifier = identifier
        field.isEnabled = enabled
        field.focusWhenVisible = focused
        field.display(text)
        if focused, enabled, field.window != nil, !field.isFirstResponder { field.becomeFirstResponder() }
        else if !focused, field.isFirstResponder { field.resignFirstResponder() }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PhoneCodeTextField, context: Context) -> CGSize? {
        let lineHeight: CGFloat = uiView.font?.lineHeight ?? 0
        return CGSize(width: proposal.width ?? 240, height: max(CGFloat(52), lineHeight.rounded(.up) + 24))
    }
    static func dismantleUIView(_ field: PhoneCodeTextField, coordinator: Coordinator) {
        field.delegate = nil
        field.focusWhenVisible = false
        field.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        var focused: Binding<Bool>
        init(text: Binding<String>, focused: Binding<Bool>) { self.text = text; self.focused = focused }
        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            let current = textField.text ?? ""
            guard let selection = Range(range, in: current) else { return false }
            return MemberPhone.validCodeInput(current.replacingCharacters(in: selection, with: string))
        }
        @objc func changed(_ field: PhoneCodeTextField) {
            let value = field.text ?? ""
            guard MemberPhone.validCodeInput(value) else { field.display(text.wrappedValue); return }
            field.didEditDigits()
            text.wrappedValue = value
            field.display(text.wrappedValue)
        }
        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !focused.wrappedValue { focused.wrappedValue = true }
        }
        func textFieldDidEndEditing(_ textField: UITextField) {
            if focused.wrappedValue { focused.wrappedValue = false }
        }
    }
}


private struct PhoneRecoveryFields: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var busy: Bool
    var creatingIfNew = false
    var showOtherRecovery: (() -> Void)?
    @State private var number = ""
    @State private var code = ""
    @State private var completion = ""
    @State private var challenge: PhoneRecoveryChallenge?
    @State private var accounts: [PhoneRecoveryAccount]?
    @State private var error: String?
    @State private var codeFocused = false
    @State private var requestAvailableAt: Date?
    @State private var requestingCode = false

    var body: some View {
        if creatingIfNew {
            VStack(alignment: .leading, spacing: 24) {
                Text(localized("Verify your number"))
                    .font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("phone-entry-heading")
                VStack(alignment: .leading, spacing: 20) {
                    phoneNumberField
                    // Keep the primary action at the same position as the
                    // instructions become code entry, progress and consent.
                    ZStack(alignment: .topLeading) { initialContinuation }
                        .frame(maxWidth: .infinity,
                            minHeight: 104, alignment: .bottomLeading)
                }
                sendSection
                    .frame(minHeight: 44, alignment: .leading)
                Spacer(minLength: 0)
                alternateRecoverySection
            }
        } else {
            entrySection
            sendSection
            alternateRecoverySection
        }
    }

    private var initialTermsVersion: String? {
        creatingIfNew ? state.phoneEntryTermsVersion : nil
    }

    private var phoneNumberField: some View {
        (dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 16))) {
            if challenge != nil || initialTermsVersion != nil {
                PhoneNumberText(number: number.isEmpty ? state.verifiedPhoneNumber ?? "" : number)
                    .font(creatingIfNew ? .title : .body)
                    .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(creatingIfNew ? 0.35 : 0.5)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                    .accessibilityIdentifier("phone-entry-destination")
            } else {
                PhoneNumberEntry(text: $number,
                    placeholder: creatingIfNew ? "+1 (330) 409-7718" : localized("Phone number"),
                    identifier: "phone-recovery-number", prominent: creatingIfNew)
                    .onChange(of: number) { _, value in number = String(value.prefix(64)) }
                    .accessibilityLabel(localized("Phone number"))
                    .accessibilityIdentifier("phone-recovery-number")
                    .padding(.vertical, creatingIfNew ? 12 : 0)
                PasteButton(payloadType: String.self) { values in
                    guard !busy, values.count == 1, let pasted = pickedPhoneNumber(values[0]) else { return }
                    number = pasted
                    error = nil
                }
                .labelStyle(.iconOnly).controlSize(.small)
                .accessibilityLabel(localized("Paste phone number"))
                .accessibilityIdentifier("phone-recovery-paste")
            }
        }
        .frame(minHeight: creatingIfNew ? 72 : 44)
        .disabled(busy)
    }

    @ViewBuilder private var initialContinuation: some View {
        if initialTermsVersion != nil {
            VStack(alignment: .leading, spacing: 12) {
                Text(localized("Review the terms and privacy policy to continue."))
                    .font(.footnote).foregroundStyle(.secondary)
                PhoneEntryTermsLinks()
                    .font(.body)
            }
            .accessibilityIdentifier("phone-entry-terms")
        } else if accounts != nil {
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("phone-recovery-error")
            }
        } else if challenge != nil {
            codeEntry
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(localized("We’ll verify your number for sign-in. Where supported, we’ll also verify it for outgoing caller ID."))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("phone-entry-caller-id-consent")
                if let error {
                    Text(error).foregroundStyle(.red)
                        .accessibilityIdentifier("phone-recovery-error")
                }
            }
            .font(.footnote)
        }
    }

    private var entrySection: some View {
        Section {
            if let accounts {
                if accounts.isEmpty {
                    Text(localized("No saved account for this number."))
                        .accessibilityIdentifier("phone-recovery-empty")
                } else if error != nil,
                          let account = PhoneRecoveryAccount.preferred(in: accounts, knownAccounts: state.accountLinks) {
                    Button(localized("Try again")) {
                        Task { await restore(account) }
                    }
                    .accessibilityIdentifier("phone-recovery-retry")
                }
            } else {
                phoneNumberField
                Text(localized("People who know your number can find, message and call you in Basstok."))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("phone-contact-disclosure")
                if challenge != nil {
                    codeEntry
                }
            }
        } footer: {
            if let error, challenge == nil || accounts != nil {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("phone-recovery-error")
            }
        }
        .disabled(busy)
    }

    private var codeEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            PhoneCodeEntry(text: Binding(get: { code }, set: { value in
                guard MemberPhone.validCodeInput(value) else { return }
                code = value
                if MemberPhone.automaticallyCompletesCode(value), !busy { Task { await verify(code: value) } }
            }), focused: $codeFocused, identifier: "phone-recovery-code")
                .task(id: busy) { codeFocused = !busy }
            if let error {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("phone-recovery-error")
            } else {
                Text(localized("Enter the verification code."))
                    .foregroundStyle(.secondary).accessibilityIdentifier("phone-code-instruction")
            }
        }
        .font(.footnote)
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 320 : 240, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(busy)
    }

    private var sendSection: some View {
        Section {
            if let version = initialTermsVersion {
                Button {
                    Task {
                        guard !busy else { return }
                        busy = true
                        await state.acceptCurrentTerms(version: version, confirming: false)
                        busy = false
                    }
                } label: {
                    InlineActionProgressLabel(localized("Agree and continue"), isRunning: busy)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(busy)
                .accessibilityIdentifier("phone-entry-accept-terms")
            } else if creatingIfNew, accounts != nil, error != nil {
                Button {
                    Task {
                        if let accounts, let account = PhoneRecoveryAccount.preferred(in: accounts, knownAccounts: state.accountLinks) {
                            await restore(account)
                        } else { await create() }
                    }
                } label: {
                    InlineActionProgressLabel(localized("Try again"), isRunning: busy)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(busy)
                .accessibilityIdentifier("phone-entry-retry")
            } else if challenge != nil, accounts == nil || busy {
                Button {
                    let submittedCode = code
                    Task { await verify(code: submittedCode) }
                } label: {
                    InlineActionProgressLabel(localized("Continue"), isRunning: busy)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!MemberPhone.validCode(code)).allowsHitTesting(!busy)
                .accessibilityIdentifier("phone-recovery-continue")
            } else if challenge == nil { requestCodeButton(resending: false) }
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder private var alternateRecoverySection: some View {
        if !state.isAuthenticated,
           showOtherRecovery != nil || (challenge != nil && state.pendingCreationHostname == nil) {
            Section {
                if challenge != nil, accounts == nil, state.pendingCreationHostname == nil {
                    requestCodeButton(resending: true)
                }
                HStack(spacing: 24) {
                    Spacer(minLength: 0)
                    if challenge != nil && state.pendingCreationHostname == nil {
                        Button(localized("Use a different number")) {
                            challenge = nil
                            accounts = nil
                            code = ""
                            completion = ""
                            error = nil
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("phone-recovery-reset")
                    }
                    if let showOtherRecovery {
                        Button(localized("Use another way"), action: showOtherRecovery)
                            .disabled(busy || state.pendingCreationHostname != nil)
                            .accessibilityIdentifier("alternate-recovery")
                    }
                }
            }
            .listRowBackground(Color.clear)
        }
    }

    // Only an explicit action requests
    // another code. The server admits every request and supplies any cooldown.
    private func requestCodeButton(resending: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let title = localized(resending ? "Send a new code" : "Text me a code")
            let button = Button { Task { await send() } } label: {
                Text(title)
                    .opacity(requestingCode ? 0 : 1)
                    .frame(minHeight: 22)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        if requestingCode {
                            ProgressView().controlSize(.regular).accessibilityHidden(true)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                    .accessibilityValue(requestingCode ? localized("In progress") : "")
            }
            .disabled(busy || requestAvailableAt.map { $0 > context.date } == true ||
                (creatingIfNew ? pickedPhoneNumber(number).map(MemberPhone.validNumber) != true : number.isEmpty))
            .accessibilityIdentifier(resending ? "phone-recovery-resend" : "phone-recovery-send")
            if resending { button.buttonStyle(.borderless).frame(minHeight: 44) }
            else { button.buttonStyle(.borderedProminent).controlSize(.large) }
        }
    }

    private func send() async {
        guard !busy, accounts == nil, initialTermsVersion == nil, state.pendingCreationHostname == nil,
              requestAvailableAt.map({ $0 > Date() }) != true else { return }
        if let normalized = pickedPhoneNumber(number) { number = normalized }
        guard MemberPhone.validNumber(number) else { error = localized("Include the country code."); return }
        busy = true
        requestingCode = true
        error = nil
        defer {
            requestingCode = false
            busy = false
        }
        do {
            let nextCompletion = try StableIdentity.sessionToken()
            let nextChallenge = try await state.requestPhoneRecovery(number: number, completion: nextCompletion,
                voiceCallerIDConsent: creatingIfNew)
            // A refused resend must not detach the still-visible code field
            // from its original challenge and completion secret.
            completion = nextCompletion
            challenge = nextChallenge
            code = ""
            requestAvailableAt = nil
        } catch let failure as BasstokAPIError {
            self.error = failure.phoneCodeRequestMessage
            if failure.status == 429, failure.code == "phone_verification_limited",
               let delay = failure.retryAfter, delay.isFinite, delay > 0, delay <= 86400 {
                requestAvailableAt = Date().addingTimeInterval(delay)
            }
        } catch { self.error = localized("Couldn’t continue. Try again later.") }
    }

    private func verify(code submittedCode: String) async {
        guard !busy, let challenge, MemberPhone.validCode(submittedCode) else { return }
        busy = true
        error = nil
        codeFocused = false
        defer { busy = false }
        do {
            let matches = try await state.verifyPhoneRecovery(challenge: challenge.verification_id, completion: completion, code: submittedCode)
            code = ""
            accounts = matches
            if let account = PhoneRecoveryAccount.preferred(in: matches, knownAccounts: state.accountLinks) {
                try await state.recoverPhoneSession(challenge: challenge.verification_id, completion: completion,
                    account: account)
            } else if matches.isEmpty, creatingIfNew {
                try await state.createAccount(phoneProof: (challenge.verification_id, completion))
            }
        } catch {
            code = ""
            self.error = creatingIfNew && accounts?.isEmpty == true ? localized("Couldn’t open Basstok") :
                localized(creatingIfNew ? "Couldn’t verify the code. Try again." :
                    "Couldn’t sign in. Check the code or request a new one.")
        }
    }

    private func create() async {
        guard !busy, creatingIfNew, accounts?.isEmpty == true, let challenge else { return }
        busy = true
        defer { busy = false }
        do {
            try await state.createAccount(phoneProof: (challenge.verification_id, completion))
            error = nil
        }
        catch { self.error = localized("Couldn’t open Basstok") }
    }

    private func restore(_ account: PhoneRecoveryAccount) async {
        guard !busy, let challenge else { return }
        busy = true
        defer { busy = false }
        do {
            try await state.recoverPhoneSession(challenge: challenge.verification_id, completion: completion,
                account: account)
            error = nil
        } catch { self.error = localized("Couldn’t sign in. Request a new code.") }
    }
}


struct AuthenticationView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var creating = false
    var phoneRecovery = true
    var selectsAccount = false
    @State private var joining = false
    @State private var hostname = ""
    @State private var privacy = AccountCreationPrivacy.private
    @State private var email = ""
    @State private var recoveryLink = ""
    @State private var emailSignInSent = false
    @State private var signInLink = ""
    @State private var emailSignInFailed = false
    @State private var recoverySent = false
    @State private var replacementComplete = false
    @State private var error: String?
    @State private var busy = false
    @State private var alternateRecovery = false
    @State private var choosesRecoveryAccount = false
    @State private var recoveryAddress = ""
    @State private var recoveryOrigin: URL?
    @FocusState private var communityNameFocused: Bool
    @FocusState private var recoveryAddressFocused: Bool

    private var enrollment: Bool { creating || joining || state.founderEntry != nil }
    private var creatingCommunity: Bool { creating && state.creationDestination == .community }
    private var creatingNamedAccount: Bool { creating && state.creationDestination == .namedAccount }
    private var enteringName: Bool { creatingCommunity || creatingNamedAccount }
    private var creationAddress: String? {
        let name = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffix = ".basstok.com"
        if creatingNamedAccount, name.hasSuffix(suffix) {
            return CommunityAddress.hostname(String(name.dropLast(suffix.count)))
        }
        return CommunityAddress.hostname(name)
    }
    private var inProgress: Bool {
        busy || state.authenticationStep == .completing || (creatingCommunity && state.phase == .connecting)
    }
    private var selectsRecoveryAccount: Bool { !enrollment && (selectsAccount || choosesRecoveryAccount) }
    private var hasRecoveryTarget: Bool {
        !selectsRecoveryAccount || (recoveryOrigin != nil && recoveryOrigin == state.connection?.baseURL)
    }

    private var enrollmentTitle: String {
        if enteringName { return localized(busy || state.pendingCreationHostname == nil ? "Create" : "Try again") }
        if creating { return localized(state.pendingCreationHostname == nil ? "Add account" : "Try again") }
        return localized(state.founderEntry == nil ? (state.connection?.baseURL.host == "basstok.com" ? "Start using Basstok" : "Join now") : "Continue")
    }

    private var emailSignInField: some View {
        TextField(localized(state.isCommunityContext ? "Required" : "Email address"), text: $email)
            .textContentType(.emailAddress).keyboardType(.emailAddress)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .accessibilityLabel(localized("Email address"))
    }

    var body: some View {
        NavigationStack {
            Form {
                if enrollment {
                    Section {
                        if creating {
                            if creatingCommunity {
                                Picker(localized("Privacy"), selection: $privacy) {
                                    Text(localized("Public")).tag(AccountCreationPrivacy.public)
                                    Text(localized("Private")).tag(AccountCreationPrivacy.private)
                                }.pickerStyle(.menu).accessibilityIdentifier("creation-privacy")
                                    .disabled(state.pendingCreationHostname != nil)
                            }
                            if enteringName {
                                let label = localized(creatingCommunity ? "Community name" : "Name")
                                LabeledContent(label) {
                                    TextField(localized("Required"), text: $hostname)
                                        .frame(minHeight: 44)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                        .keyboardType(.URL).accessibilityLabel(label)
                                        .focused($communityNameFocused)
                                        .submitLabel(.done)
                                        .onSubmit { communityNameFocused = false }
                                        .onChange(of: hostname) { _, value in
                                            if creatingCommunity { hostname = String(value.prefix(63)) }
                                        }
                                        .accessibilityIdentifier("creation-hostname")
                                        .disabled(state.pendingCreationHostname != nil)
                                }
                            } else if let pendingHostname = state.pendingCreationHostname {
                                Text(pendingHostname.isEmpty ? localized("Personal account") : "https://" + pendingHostname)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                    .accessibilityIdentifier("creation-hostname")
                                if !busy && state.authenticationStep != .completing {
                                    Text(localized("Couldn’t finish setting up your account. Try again to continue."))
                                        .foregroundStyle(.secondary)
                                        .accessibilityIdentifier("creation-pending")
                                }
                            }
                        }
                        if !enteringName {
                            Button(enrollmentTitle) { Task { await enroll() } }
                                .accessibilityIdentifier("join-now")
                        }
                        if !creating && state.founderEntry == nil {
                            Button(localized("Back to sign in")) { joining = false }
                        }
                    } footer: {
                        if enteringName {
                            VStack(alignment: .leading, spacing: 8) {
                                if let address = state.pendingCreationHostname ?? creationAddress {
                                    Text(verbatim: address)
                                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                        .accessibilityLabel(localized("Web address: {0}", "https://" + address))
                                        .accessibilityIdentifier("creation-web-address")
                                }
                                if creatingNamedAccount {
                                    Text(localized("Your new account starts private."))
                                } else {
                                    Text(localized(privacy == .private ?
                                        "Only members can read posts. New members need an invitation." :
                                        "Anyone can read public posts and join. You can choose a narrower audience for a post."))
                                    Text(localized("A basstok.com address is included. A separate domain is optional and can come later."))
                                    if state.pendingCreationHostname != nil, !inProgress {
                                        Text(localized("Couldn’t finish setting up your community. Try again to continue."))
                                            .accessibilityIdentifier("creation-pending")
                                    }
                                }
                            }
                        } else if creating {
                            Text(localized("Your home starts private and includes a web address. Publish whenever you’re ready."))
                        } else { Text(localized("Start now. Add an email later to keep access to your account.")) }
                    }
                }
                if !enrollment, state.connection?.baseURL.host == "basstok.com", phoneRecovery, !alternateRecovery {
                    PhoneRecoveryFields(busy: $busy).id(state.sessionAuthorizationContextID)
                    Section {
                        Button(localized("Use another way")) {
                            choosesRecoveryAccount = true
                            alternateRecovery = true
                        }
                            .disabled(busy)
                            .accessibilityIdentifier("alternate-recovery")
                    }
                }
                if selectsRecoveryAccount { recoveryAccountSection }
                if !enrollment && hasRecoveryTarget && (state.connection?.baseURL.host != "basstok.com" || !phoneRecovery || alternateRecovery) {
                    Section {
                        if state.isCommunityContext {
                            LabeledContent(localized("Email")) { emailSignInField }
                        } else { emailSignInField }
                    } header: {
                        if state.isCommunityContext {
                            Text(localized("Sign in to {0}", state.connection?.account?.name ?? state.connection?.baseURL.host ?? localized("Community")))
                                .accessibilityIdentifier("community-authentication-target")
                        } else { Text(localized("Sign in with email")) }
                    }
                    Section {
                        Button(localized("Send email")) {
                            Task {
                                busy = true
                                defer { busy = false }
                                do {
                                    try await state.requestEmailSignIn(email)
                                    signInLink = ""
                                    emailSignInFailed = false
                                    emailSignInSent = true
                                    error = nil
                                }
                                catch { self.error = localized("Couldn’t send the email. Try again.") }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(email.isEmpty)
                    } footer: {
                        if emailSignInSent {
                            Text(localized("If this email belongs to your account, open its link on this device to continue."))
                                .accessibilityIdentifier("email-sign-in-sent")
                        }
                    }
                    .listRowBackground(Color.clear)
                    Section {
                        DisclosureGroup(localized("Already have the email?")) {
                            if !signInLink.isEmpty {
                                Text(localized("Paste the email link"))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("email-sign-in-link-label")
                            }
                            SecureField(localized("Paste the email link"), text: $signInLink)
                                .textContentType(.oneTimeCode)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .onChange(of: signInLink) { _, link in
                                    guard !busy, !link.isEmpty,
                                          link.utf8.count <= 2048,
                                          let components = URLComponents(string: link),
                                          components.queryItems?.contains(where: {
                                              $0.name == "email_sign_in_token" && $0.value?.utf8.count == 64
                                          }) == true else { return }
                                    Task { await exchangePastedLink() }
                                }
                        }
                        if emailSignInFailed {
                            if let error {
                                Text(error).foregroundStyle(.red)
                                    .accessibilityIdentifier("authentication-error")
                            }
                            Button(localized("Try again")) { Task { await exchangePastedLink() } }
                                .disabled(signInLink.isEmpty)
                        }
                    }
                    Section {
                        Button(localized(state.isCommunityContext ? "Use a passkey" : "Use phone or device")) {
                            Task { await state.authenticate() }
                        }
                        .accessibilityIdentifier("passkey-sign-in")
                    } footer: {
                        Text(localized(state.isCommunityContext ? "Use a passkey saved for this community." :
                            "Use the device you saved your account with."))
                    }
                    if !selectsRecoveryAccount, !state.isAuthenticated, let hostname = state.connection?.baseURL.host,
                       hostname != "basstok.com" {
                        Section {
                            Button(localized(state.isCommunityContext ? "Join community" : "New here? Join")) {
                                if state.isCommunityContext {
                                    Task { await state.authenticate(purpose: .join) }
                                } else { joining = true }
                            }
                            .accessibilityIdentifier("join-community")
                        } footer: {
                            if state.isCommunityContext {
                                Text(localized("Join this community with a new membership. You can save a way to sign in later."))
                            }
                        }
                    }
                    Section {
                        DisclosureGroup(localized("Replace lost or stolen passkeys")) {
                            Text(localized("Use a verified recovery email to replace a lost passkey."))
                            TextField(localized("Recovery email"), text: $email)
                                .textContentType(.emailAddress).keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button(localized("Send recovery email")) {
                                Task {
                                    busy = true
                                    defer { busy = false }
                                    do { try await state.requestAccountRecovery(email); recoverySent = true; error = nil }
                                    catch { self.error = error.localizedDescription }
                                }
                            }.disabled(email.isEmpty)
                            if recoverySent {
                                Text(localized("If this address can recover an account, a recovery email is on its way. Open its link to create your replacement passkey."))
                            }
                            DisclosureGroup(localized("Link didn’t open the app?")) {
                                SecureField(localized("Paste the recovery link"), text: $recoveryLink)
                                    .textContentType(.oneTimeCode)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                Button(localized("Create replacement passkey")) {
                                    Task { await recover() }
                                }.disabled(recoveryLink.isEmpty)
                            }
                            if replacementComplete {
                                Text(localized("Your new passkey is ready. Choose Use phone or device to open your account."))
                            }
                        }
                    }
                }
                if let error, !emailSignInFailed, !creating || enteringName || state.pendingCreationHostname == nil {
                    Text(error).foregroundStyle(.red)
                        .accessibilityIdentifier("authentication-error")
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .allowsHitTesting(!inProgress)
            .navigationTitle(localized(creating ? (creatingCommunity ? "New community" : "Add account") : enrollment ? "Welcome" : "Sign in"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized(enteringName || state.isCommunityContext ? "Cancel" : "Done")) { dismiss() }
                        .disabled(inProgress)
                        .accessibilityIdentifier("authentication-close")
                }
                if enteringName {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { Task { await enroll() } } label: {
                            InlineActionProgressLabel(enrollmentTitle, isRunning: inProgress)
                        }
                            .accessibilityIdentifier("join-now")
                        .disabled(inProgress ||
                            (state.pendingCreationHostname == nil && creationAddress == nil))
                    }
                }
            }
        }
        .interactiveDismissDisabled(inProgress)
        .presentationDetents([.large])
        .onAppear {
            if creating, let pending = state.pendingCreationHostname {
                hostname = enteringName && pending.hasSuffix(".basstok.com")
                    ? String(pending.dropLast(".basstok.com".count)) : pending
            }
            if creating, let pending = state.pendingCreationPrivacy { privacy = pending }
        }
        .onChange(of: state.pendingCreationHostname) { _, pending in
            if creating, !enteringName, let pending { hostname = pending }
        }
        .onChange(of: state.pendingCreationPrivacy) { _, pending in
            if creating, let pending { privacy = pending }
        }
        .onChange(of: state.isAuthenticated) { _, authenticated in
            if authenticated && !enrollment { dismiss() }
        }
    }

    // The same Account URL/link and scoped connect operation used by Accounts,
    // kept inside the current recovery task instead of opening another picker.
    private var recoveryAccountSection: some View {
        Section {
            if let recoveryOrigin, recoveryOrigin == state.connection?.baseURL {
                LabeledContent(localized("Account"), value: recoveryOrigin.host ?? recoveryOrigin.absoluteString)
                    .accessibilityIdentifier("recovery-account-target")
                Button(localized("Change account")) {
                    self.recoveryOrigin = nil
                    clearRecoveryFields()
                    recoveryAddressFocused = true
                }.accessibilityIdentifier("recovery-account-change")
            } else {
                LabeledContent(localized("Address")) {
                    TextField("name.basstok.com", text: $recoveryAddress)
                        .textContentType(.URL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($recoveryAddressFocused).submitLabel(.continue)
                        .onSubmit { Task { await openRecoveryAccount(recoveryAddress) } }
                        .onChange(of: recoveryAddress) { _, value in recoveryAddress = String(value.prefix(2048)) }
                        .accessibilityLabel(localized("Basstok address"))
                        .accessibilityIdentifier("recovery-account-address")
                }
                Button(localized("Continue")) { Task { await openRecoveryAccount(recoveryAddress) } }
                    .disabled(recoveryAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("recovery-account-open")
                ForEach(state.accountLinks) { account in
                    Button(account.name) { Task { await openRecoveryAccount(account.origin) } }
                        .accessibilityIdentifier("recovery-account-link-" + account.accountID)
                }
            }
        } footer: {
            if !hasRecoveryTarget { Text(localized("Open your account link to sign in.")) }
        }
    }

    private func clearRecoveryFields() {
        email = ""; signInLink = ""; recoveryLink = ""
        emailSignInSent = false; emailSignInFailed = false; recoverySent = false
        replacementComplete = false; error = nil
    }

    private func openRecoveryAccount(_ address: String) async {
        guard !busy else { return }
        busy = true
        recoveryAddressFocused = false
        clearRecoveryFields()
        defer { busy = false }
        if let origin = await state.selectRecoveryAccount(address) {
            recoveryOrigin = origin
            if state.isAuthenticated { dismiss() }
        } else if state.notice == nil {
            error = localized("Couldn’t open this account. Check its address and try again.")
        }
    }

    private func exchangePastedLink() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await state.completeEmailSignIn(link: signInLink)
            signInLink = ""
            emailSignInFailed = false
            error = nil
        } catch {
            emailSignInSent = false
            emailSignInFailed = true
            self.error = localized("Couldn’t open your account. Retry the link or request a new email.")
        }
    }

    private func enroll() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if creating {
            communityNameFocused = false
            error = nil
            do {
                let requestedHostname: String
                if let pending = state.pendingCreationHostname {
                    requestedHostname = pending
                } else if enteringName {
                    guard let address = creationAddress else {
                        throw BasstokTransportError.invalidCommunityAddress
                    }
                    requestedHostname = address
                } else { requestedHostname = "" }
                try await state.createAccount(hostname: requestedHostname, privacy: creatingCommunity ? privacy : .private)
                dismiss()
            } catch is CancellationError {} catch is URLError {
                self.error = localized("Couldn’t reach Basstok. Try again.")
            } catch { self.error = error.localizedDescription }
        } else {
            await state.authenticate(purpose: state.founderEntry == nil ? .join : .founder)
        }
    }

    private func recover() async {
        busy = true
        defer { busy = false }
        do {
            guard let origin = state.connection?.baseURL else { throw BasstokTransportError.invalidCommunityAddress }
            let token = try RecoveryLink.token(recoveryLink, origin: origin)
            try await state.replacePasskey(recoveryToken: token)
            recoveryLink = ""
            replacementComplete = true
            error = nil
        } catch is CancellationError {} catch { self.error = passkeyErrorMessage(error) }
    }
}

struct RecoveryPasskeyView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let entry: RecoveryEntry
    @State private var completed = false
    @State private var operation: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text((entry.origin.host ?? "").replacingOccurrences(of: ".", with: ".\u{200B}"))
                        .font(.headline).accessibilityLabel(entry.origin.host ?? "")
                    Text(localized(completed
                        ? "Your new passkey is ready. Continue to open your account."
                        : "Replace your passkeys and sign out other devices. Then open your account with the new passkey."))
                    if completed {
                        Button(localized("Continue with device")) {
                            state.recoveryEntry = nil
                            Task { await state.authenticate() }
                        }.accessibilityIdentifier("recovery-sign-in")
                    } else {
                        Button(localized("Create replacement passkey")) {
                            operation = Task {
                                defer { operation = nil }
                                do {
                                    try await state.recoverFromLink(entry)
                                    try Task.checkCancellation()
                                    completed = true
                                    error = nil
                                } catch is CancellationError {} catch { self.error = passkeyErrorMessage(error) }
                            }
                        }
                        .disabled(operation != nil || !state.hasStarted)
                        .accessibilityIdentifier("recovery-replace-passkey")
                    }
                    if operation != nil { ProgressView(localized("Continue with your passkey…")) }
                    if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("recovery-link-error") }
                }
            }
            .navigationTitle(localized("Replace lost or stolen passkeys"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized(completed ? "Done" : "Cancel")) {
                        operation?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .onDisappear { operation?.cancel() }
        .presentationDetents([.large])
    }
}

struct RecoveryEmailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RecoveryEmailForm(admittedUnder: state.presentationPublicationFence()) { dismiss() }
        }
        .presentationDetents([.large])
    }
}


struct RecoveryEmailForm: View {
    @Environment(AppState.self) private var state
    @State private var admitted: AppState.PresentationPublicationFence
    @State private var email = ""
    @State private var sent = false
    @State private var error: String?
    @State private var active = true
    @State private var operation: Task<Void, Never>?
    @State private var operationID: UUID?
    private let backTitle: String?
    private let close: () -> Void

    init(admittedUnder fence: AppState.PresentationPublicationFence, backTitle: String? = nil,
        close: @escaping () -> Void) {
        _admitted = State(initialValue: fence)
        self.backTitle = backTitle
        self.close = close
    }

    private var current: Bool {
        active && state.canPublishPresentation(admitted) && !state.accountPresentationUnavailable
    }

    private var isEnteredEmailVerified: Bool {
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalizedEmail.isEmpty && normalizedEmail == state.memberSafety?.recoveryEmail &&
            state.memberSafety?.recoveryEmailVerifiedAt != nil && (!state.activatesManager || !state.isPendingFounder)
    }

    var body: some View {
        Form {
            Section {
                Text(localized(state.activatesManager
                    ? "Add a recovery email to manage this community."
                    : "Add an email so you can get back in on another device."))
                LabeledContent(localized("Email address")) {
                    TextField(localized("Required"), text: $email)
                        .textContentType(.emailAddress).keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel(localized("Email address"))
                        .accessibilityIdentifier("recovery-email")
                }
                Button(localized(sent ? "Send another verification email" : state.activatesManager ? "Verify email" : "Save with email")) {
                    sendEmail()
                }.disabled(email.isEmpty || operation != nil || isEnteredEmailVerified)
                    .accessibilityIdentifier("verify-recovery-email")
                if sent && !isEnteredEmailVerified {
                    Text(localized("Open the email and verify your address, then return here. Your draft stays on this device."))
                    Button(localized("I’ve verified my email")) { refreshAccess() }
                        .disabled(operation != nil)
                        .accessibilityIdentifier("refresh-recovery-email")
                }
                if isEnteredEmailVerified {
                    Text(localized(state.activatesManager
                        ? "Recovery email verified. You can return to your draft and try the action again."
                        : "Recovery email verified"))
                        .accessibilityIdentifier("recovery-email-verified")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .accessibilityIdentifier("recovery-email-form")
        .disabled(!current)
        .navigationTitle(localized(state.activatesManager ? "Recovery email" : "Save account"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(backTitle != nil)
        .toolbar {
            if let backTitle {
                ToolbarItem(placement: .topBarLeading) {
                    Button { finish() } label: {
                        SwiftUI.Label(backTitle, systemImage: "chevron.backward")
                    }
                    .accessibilityIdentifier("recovery-email-back")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Done")) { finish() }
            }
        }
        .task {
            guard current else { return }
            email = state.memberSafety?.recoveryEmail ?? ""
        }
        .onChange(of: state.presentationPublicationFence()) { invalidate() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { invalidate() }
        }
        .onDisappear { invalidate() }
    }

    private func sendEmail() {
        guard current, operation == nil, !email.isEmpty, !isEnteredEmailVerified else { return }
        let submitted = email
        let id = UUID()
        operationID = id
        operation = Task {
            defer { if operationID == id { operation = nil; operationID = nil } }
            guard !Task.isCancelled, current, operationID == id else { return }
            do {
                try await state.sendRecoveryEmail(submitted)
                guard !Task.isCancelled, current, operationID == id else { return }
                sent = true; error = nil
            } catch {
                guard !Task.isCancelled, current, operationID == id else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func refreshAccess() {
        guard current, operation == nil else { return }
        let id = UUID()
        operationID = id
        operation = Task {
            defer { if operationID == id { operation = nil; operationID = nil } }
            guard !Task.isCancelled, current, operationID == id else { return }
            await state.refreshAccountAccess()
        }
    }

    private func finish() {
        invalidate()
        close()
    }

    private func invalidate() {
        active = false
        operationID = nil
        operation?.cancel()
        operation = nil
    }
}



private struct AccountNameView: View {
    let originatingTab: AppTab
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var receiving = SettingsReceivingNumber()
    private struct PhoneContext: Equatable {
        let scope: PersonalPresentation.Scope
        let authorizationID: UUID
        let active: Bool
    }
    private var phoneContext: PhoneContext {
        .init(scope: state.personalPresentationScope, authorizationID: state.sessionAuthorizationContextID,
            active: scenePhase == .active && state.selectedTab == originatingTab && state.isAuthenticated &&
                !state.isCommunityContext && !state.accountPresentationUnavailable && state.memberSafety?.canUseManagedPhone == true)
    }
    private var numberManagementAvailable: Bool {
        guard BasstokDistribution.includesPaidOffer, phoneContext.active,
              let status = receiving.status(in: state, owner: state.currentMemberIdentity) ?? state.cachedAccountPhoneNumber else { return false }
        // The same owner-scoped hint as Phone's former menu. The destination
        // still checks current setup and release authority before acting.
        return status.hasNumberToManage || status.canEnsure
    }

    var body: some View {
        Form {
            ContactCardIdentity(name: state.ownProfileName, identifier: "account-profile",
                subtitle: state.ownProfileName != state.ownIdentityLabel ? state.ownIdentityLabel : nil) {
                ProfilePhotoPicker(size: 96, fallback: .illustrated)
            } actions: { EmptyView() }
            Section {
                NavigationLink {
                    AccountNameEditor().id(state.sessionAuthorizationContextID)
                } label: {
                    LabeledContent(localized("Name"), value: state.ownDisplayName ?? localized("Not set"))
                }
                .accessibilityIdentifier("account-edit-name")
            }
            if !state.isCommunityContext, state.privateContacts.canRead {
                Section {
                    NavigationLink(localized("My Card")) {
                        MyContactCardView(originatingTab: originatingTab).id(state.sessionAuthorizationContextID)
                    }.accessibilityIdentifier("profile-my-card")
                }
            }
            if state.isCommunityContext {
                Section {
                    NavigationLink(localized("Privacy")) {
                        MemberPrivacyView().id(state.sessionAuthorizationContextID)
                    }
                    .accessibilityIdentifier("member-privacy")
                }
            }
            AccountAccessSections().id(state.sessionAuthorizationContextID)
            if phoneContext.active {
                Section {
                    if numberManagementAvailable {
                        NavigationLink(localized("My Number")) {
                            PhoneNumberSetupView().id(state.sessionAuthorizationContextID)
                        }.accessibilityIdentifier("service-calling")
                    }
                    NavigationLink(localized("Usage")) {
                        AccountUsageView().id(state.sessionAuthorizationContextID)
                    }.accessibilityIdentifier("account-usage-details")
                }
            }
            if let shared = state.sharedCallingState, !state.isCommunityContext,
               !shared.lines.isEmpty || (shared.canManage && shared.enterprise) {
                Section {
                    NavigationLink(localized("Shared phone lines")) {
                        SharedCallingSettingsView().id(state.sessionAuthorizationContextID)
                    }.accessibilityIdentifier("shared-calling-settings")
                }
            }
        }
        .navigationTitle(localized("Profile"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: state.personalPresentationScope) {
            if state.isAuthenticated && !state.isCommunityContext { _ = try? await state.sharedCalling() }
        }
        .task(id: phoneContext) {
            guard phoneContext.active else { receiving.clear(); return }
            await receiving.load(in: state, owner: state.currentMemberIdentity)
        }
        .onDisappear { receiving.clear() }
    }
}

// Apple Account/Contacts keep editing separate from account/security actions.

struct AccountNameEditor: View {
    @Environment(AppState.self) private var state
    var body: some View { AccountNameEditorWorkspace(name: state.ownDisplayName ?? "") }
}

private struct AccountNameEditorWorkspace: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var saving = false
    @State private var error: String?

    init(name: String) { _name = State(initialValue: name) }

    private var submittedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                TextField(localized("Display name"), text: $name)
                    .textContentType(.name)
                    .accessibilityIdentifier("account-name-input")
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .allowsHitTesting(!saving)
        .navigationTitle(localized("Name"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel")) { dismiss() }
                    .allowsHitTesting(!saving).accessibilityIdentifier("cancel-account-name")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    let authorization = state.presentationPublicationFence()
                    let owner = state.currentMemberIdentity
                    let submitted = submittedName
                    Task {
                        guard state.canPublishPresentation(authorization), owner == state.currentMemberIdentity else { return }
                        saving = true
                        error = nil
                        defer { saving = false }
                        do {
                            try await state.updateAccountName(submitted)
                            guard state.canPublishPresentation(authorization), owner == state.currentMemberIdentity else { return }
                            dismiss()
                        } catch is CancellationError {} catch { self.error = error.localizedDescription }
                    }
                } label: {
                    InlineActionProgressLabel(localized("Done"), isRunning: saving)
                }
                .disabled(submittedName.isEmpty || submittedName.utf8.count > 256 ||
                          submittedName == state.member?.displayName)
                .allowsHitTesting(!saving)
                .accessibilityIdentifier("save-account-name")
            }
        }
        .modifier(MediaEditingWorkspace())
    }
}



struct SettingsLabel: View {
    let title: String
    let symbol: String
    let color: Color
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(color, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fixedSize(horizontal: false, vertical: true).padding(.vertical, 1)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct AccountView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var presentedAsSheet = true
    var contactsRoot = false
    private let selection: Binding<AccountNavigationDestination?>?
    @State private var originatingTab: AppTab

    init(originatingTab: AppTab, presentedAsSheet: Bool = true, contactsRoot: Bool = false,
         selection: Binding<AccountNavigationDestination?>? = nil) {
        self.presentedAsSheet = presentedAsSheet
        self.contactsRoot = contactsRoot
        self.selection = selection
        _originatingTab = State(initialValue: originatingTab)
    }

    @State private var pendingRecordings: (scope: PersonalPresentation.Scope, present: Bool)?

    private var content: some View {
        let rows = List(selection: selection) {
            profileSection
            if state.showsBrowserSignIn || state.canAddNamedAccount {
                Section {
                    if state.showsBrowserSignIn { BrowserSignInButton() }
                    if state.canAddNamedAccount {
                        Button {
                            Task { await state.beginCreation(destination: .namedAccount) }
                        } label: {
                            SettingsLabel(title: localized("Add account"), symbol: "person.crop.circle.badge.plus", color: .indigo)
                        }
                        .accessibilityIdentifier("add-named-account")
                    }
                }
            }
            // Identity and subscription
            // precede the single supported-service catalogue and ordinary settings.
            if BasstokDistribution.includesPaidOffer, state.connection != nil {
                Section {
                    AccountPlanView(embedded: true).id(state.sessionAuthorizationContextID)
                }
            }
            if state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable {
                AddToBasstokSection().id(state.sessionAuthorizationContextID)
            }
            if state.isAuthenticated, !state.accountPresentationUnavailable,
               pendingRecordings?.scope == state.personalPresentationScope, pendingRecordings?.present == true {
                Section {
                    NavigationLink(localized("Recordings waiting to save"),
                        value: AccountNavigationDestination.settings(.pendingRecordings))
                        .accessibilityIdentifier("pending-call-recordings")
                }
            }
            Section {
                if contactsRoot {
                    NavigationLink(value: AccountNavigationDestination.directory(.all)) {
                        SettingsLabel(title: localized("Contacts"), symbol: "person.crop.circle", color: .gray)
                    }.accessibilityIdentifier("contacts-list-all")
                }
                if state.canUsePersonalCustody {
                    NavigationLink(value: AccountNavigationDestination.settings(.importedConversations)) {
                        SettingsLabel(title: localized("Imported conversations"), symbol: "clock.arrow.circlepath", color: .blue)
                    }
                    .accessibilityIdentifier("account-imported-conversations")
                    if !state.isCommunityContext {
                        NavigationLink(value: AccountNavigationDestination.settings(.savedContributions)) {
                            SettingsLabel(title: localized("Saved contributions"), symbol: "doc.on.doc", color: .indigo)
                        }
                        .accessibilityIdentifier("account-saved-contributions")
                    }
                }
                if state.isAuthenticated {
                    NavigationLink(value: AccountNavigationDestination.settings(.privacy)) {
                        SettingsLabel(title: localized("Privacy"), symbol: "hand.raised.fill", color: .purple)
                    }
                    .accessibilityIdentifier("member-privacy")
                }
                NavigationLink(value: AccountNavigationDestination.settings(.about)) {
                    SettingsLabel(title: localized("About"), symbol: "info.circle", color: .gray)
                }
                .accessibilityIdentifier("account-about")
            }
        }
        return Group {
            if selection != nil { rows.listStyle(.sidebar) }
            else { rows }
        }
        .navigationTitle(localized("Account"))
        .navigationBarTitleDisplayMode(presentedAsSheet ? .inline : .large)

        .accessibilityIdentifier("account-options")
        .toolbar {
            if presentedAsSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Done")) { dismiss() }
                        .accessibilityIdentifier("settings-close")
                }
            }
        }
    }

    var body: some View {
        Group {
            if contactsRoot { content }
            else {
                NavigationStack {
                    content.navigationDestination(for: AccountNavigationDestination.self) { route in
                        if case let .settings(settings) = route {
                            AccountSettingsDestinationView(destination: settings, originatingTab: originatingTab)
                        }
                    }
                }
            }
        }
        .presentationDetents([.large])
        .sheet(isPresented: Binding(get: { state.showsRecoveryEmail }, set: { state.showsRecoveryEmail = $0 })) {
            RecoveryEmailView()
        }
        .task(id: state.personalPresentationScope) {
            let scope = state.personalPresentationScope
            let pending = await state.hasPendingCallRecordings()
            guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
            pendingRecordings = (scope, pending)
        }
        .modifier(MediaEditingWorkspace())
    }

    private var profileSection: some View {
        Section {
            if let member = state.member, state.isAuthenticated {
                HStack(spacing: 14) {
                    ProfilePhotoPicker()
                    NavigationLink(value: AccountNavigationDestination.settings(.profile)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.ownProfileName).font(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("account-member-name")
                            if state.ownProfileName != state.ownIdentityLabel {
                                Text(state.ownIdentityLabel).font(.subheadline).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("account-member-identity")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .accessibilityIdentifier("edit-account-name-\(member.id)")
                }
            } else if !state.isAuthenticated {
                Button {
                    Task { await state.openBasstok() }
                } label: {
                    SettingsLabel(title: localized(state.pendingCreationHostname == nil ? "Sign in" : "Continue"),
                                  symbol: "key.fill", color: .orange)
                }
                .accessibilityIdentifier("show-sign-in")
            }
        }
    }
}

// The Account tab's bound path owns every first-level push. Native child
// links can keep their original local state and Back/Cancel behavior; a
// deliberate tab selection removes their typed parent without replacing
// the Account root or the current Member's other workspaces.
struct AccountSettingsDestinationView: View {
    @Environment(AppState.self) private var state
    let destination: AccountNavigationDestination.Settings
    let originatingTab: AppTab
    var close: (() -> Void)? = nil

    var body: some View {
        switch destination {
        case .profile:
            AccountNameView(originatingTab: originatingTab).id(state.sessionAuthorizationContextID)
        case .privacy:
            MemberPrivacyView().id(state.sessionAuthorizationContextID)
        case .about:
            AccountAboutView()
        case .pendingRecordings:
            PendingCallRecordingsView().id(state.sessionAuthorizationContextID)
        case .importedConversations:
            ImportedCustodyConversations(fence: state.presentationPublicationFence())
                .id(state.sessionAuthorizationContextID)
        case .savedContributions:
            SavedCustodyContributions(fence: state.presentationPublicationFence())
                .id(state.sessionAuthorizationContextID)
        case .addBasstok:
            CommunitySearchView()
        case .addXenForo:
            LinkedWebsiteEntryView(admittedScope: state.personalPresentationScope, close: close)
        case let .mailboxProvider(entry):
            let scope = state.personalPresentationScope
            let authorization = state.sessionAuthorizationContextID
            MailboxImportView(embedded: true, entry: entry, onCompletion: {
                guard scope == state.personalPresentationScope,
                      authorization == state.sessionAuthorizationContextID, !state.isCommunityContext else { return }
                state.showsAccount = false
                _ = state.selectPrimaryDestination(.email)
            }, onClose: close).id(state.sessionAuthorizationContextID)
        }
    }
}


// One setting for the signed-in number. Account number replacement remains a
// separate task; no field in the caller-ID journey accepts another number.
private struct PhoneNumberSettingsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let scope: PersonalPresentation.Scope
    let owner: MemberIdentity
    @State private var verification: AppState.CallerIDVerificationContext?
    @State private var operation: Task<Void, Never>?
    @State private var callerIDError: String?
    @State private var phoneError: String?

    private var current: Bool {
        state.isAuthenticated && !state.isCommunityContext && !state.phoneVerificationRequired &&
            !state.accountPresentationUnavailable && !state.accountAddressUnavailable &&
            state.memberSafety?.deletionRequestedAt == nil &&
            scope.matchesAccountRead(state.personalPresentationScope) && owner == state.currentMemberIdentity
    }
    private var selection: PhoneCallerIDSelection? { current ? state.phoneCallerIDSelection : nil }
    private var currentVerification: AppState.CallerIDVerificationContext? {
        guard let verification, state.isCurrentCallerIDVerification(verification) else { return nil }
        return verification
    }
    private struct Read: Equatable {
        let number: String?
        let active: Bool
        let canReadCallerID: Bool
        let verifying: Bool
    }
    private var read: Read {
        .init(number: state.verifiedPhoneNumber, active: current && scenePhase == .active,
              canReadCallerID: state.canReadCallerIDSelection, verifying: currentVerification != nil)
    }

    var body: some View {
        Form {
            if current {
                if let number = state.verifiedPhoneNumber {
                    Section {
                        PhoneNumberText(number: number)
                            .accessibilityIdentifier("phone-verified-number")
                        callerIDRows(number: number)
                    } header: {
                        Text(localized("Verified phone number"))
                    } footer: {
                        if selection?.capability != nil, selection?.preference?.storedFingerprint == nil ||
                            selection?.preference == .verifiedPersonal(PhoneCallerIDPreference.fingerprint(number)) {
                            Text(localized("When off, calls use the Basstok number."))
                        } else {
                            Text(localized("Your number isn’t published."))
                        }
                    }
                    if let phoneError {
                        Section {
                            Text(phoneError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("phone-error")
                            Button(localized("Refresh status")) { refresh() }.disabled(operation != nil)
                        }
                    }
                    Section {
                        NavigationLink(localized("Change phone number")) { replacementForm }
                            .accessibilityIdentifier("replace-account-phone-number")
                    }
                } else {
                    AccountPhoneSection(perform: performAccountPhone)
                }
            }
        }
        .navigationTitle(localized("Phone number"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("phone-number-settings")
        .navigationDestination(isPresented: Binding(
            get: { currentVerification != nil },
            set: { if !$0 { verification = nil } }
        )) {
            if let context = currentVerification {
                CallerIDVerificationView(context: context) {
                    guard current, verification == context, !Task.isCancelled,
                          state.isCurrentCallerIDVerification(context) else { return }
                    do { try await state.selectVerifiedCallerIDAfterVerification(context) }
                    catch {
                        if current, verification == context, !Task.isCancelled,
                           state.isCurrentCallerIDVerification(context) {
                            callerIDError = localized("Your number is not available for caller ID.")
                        }
                    }
                    if current, verification == context, !Task.isCancelled { verification = nil }
                }
            }
        }
        .task(id: read) {
            guard read.active, read.number != nil, !read.verifying, operation == nil else { return }
            await refreshCurrentNumber()
        }
        .refreshable {
            guard current, operation == nil, currentVerification == nil, state.verifiedPhoneNumber != nil else { return }
            callerIDError = nil
            await refreshCurrentNumber()
        }
        .onChange(of: currentVerification) { _, context in
            // A server-confirmed number or access change retires the pending
            // on intent even if NavigationStack does not write back its
            // computed destination binding. The returned screen reads anew.
            if context == nil, verification != nil { verification = nil }
        }
        .onChange(of: current) { _, allowed in
            if !allowed {
                verification = nil; operation?.cancel(); operation = nil
                callerIDError = nil; phoneError = nil
                dismiss()
            }
        }
        .onDisappear { operation?.cancel(); operation = nil }
    }

    @ViewBuilder private func callerIDRows(number: String) -> some View {
        if let selection, selection.capability != nil || selection.preference?.storedFingerprint != nil {
            let selected = selection.preference == .verifiedPersonal(PhoneCallerIDPreference.fingerprint(number))
            let retired = selection.preference?.storedFingerprint != nil && !selected
            let personal = selection.capability?.personal
            let canTurnOn = selection.current && personal?.number == number && personal?.status != .unavailable
            if !retired {
                Toggle(localized("Use my number for caller ID"), isOn: Binding(
                    get: { self.selection?.preference == .verifiedPersonal(PhoneCallerIDPreference.fingerprint(number)) },
                    set: { setCallerID($0, number: number) }
                ))
                .disabled(operation != nil || selection.preference == nil || (!selected && !canTurnOn))
                .accessibilityIdentifier("phone-caller-id-toggle")
            }
            if retired || !selection.current || personal == nil || personal?.status == .unavailable ||
                (selected && selection.intent == .unavailable) {
                Text(localized("Your number is not available for caller ID."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("phone-caller-id-unavailable")
            }
            if retired {
                // An old number's preference is not "on" for a replacement
                // number, and "off" cannot claim a default we haven't chosen.
                Button(localized("Use Basstok number")) { setCallerID(false, number: number) }
                    .disabled(operation != nil).accessibilityIdentifier("phone-caller-id-reset")
            }
            if let callerIDError {
                Text(callerIDError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("phone-caller-id-error")
            }
            if !selection.current || callerIDError != nil {
                Button(localized("Refresh status")) { refresh() }.disabled(operation != nil)
            }
        } else if state.canReadCallerIDSelection, selection?.current != true {
            if selection == nil, callerIDError == nil {
                ProgressView().accessibilityLabel(localized("Loading phone status"))
            } else {
                Text(callerIDError ?? localized("Calling is temporarily unavailable"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(localized("Refresh status")) { refresh() }.disabled(operation != nil)
            }
        }
    }

    private var replacementForm: some View {
        Form {
            if current {
                // Preserve ordinary voice consent only for ordinary calling
                // where a fresh read rules out the separate sponsored choice.
                let ordinaryVoiceConsent = !state.canReadCallerIDSelection ||
                    (selection?.current == true && selection?.capability == nil &&
                     selection?.preference?.storedFingerprint == nil)
                AccountPhoneSection(perform: performAccountPhone,
                    purpose: .replacement(allowVoiceConsent: ordinaryVoiceConsent))
            }
        }
        .navigationTitle(localized("Change phone number"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func performAccountPhone(_ action: MemberPhoneAction) async throws -> MemberPhone {
        guard current else { throw CancellationError() }
        let result = try await state.accountPhone(action)
        guard current else { throw CancellationError() }
        return result
    }

    private func setCallerID(_ enabled: Bool, number: String) {
        guard current, operation == nil, currentVerification == nil, let selection,
              selection.preference != nil, state.verifiedPhoneNumber == number else { return }
        callerIDError = nil
        if enabled {
            guard selection.current, let personal = selection.capability?.personal, personal.number == number
            else { callerIDError = localized("Your number is not available for caller ID."); return }
            switch personal.status {
            case .verificationRequired:
                verification = state.callerIDVerificationContext(for: number)
                if verification == nil { callerIDError = localized("Your number is not available for caller ID.") }
                return
            case .available: break
            case .unavailable: return
            }
        }
        operation = Task {
            defer { operation = nil }
            guard current, state.verifiedPhoneNumber == number else { return }
            do { try await state.choosePhoneCallerID(enabled ? .verifiedPersonal : .basstok, expectedNumber: number) }
            catch {
                if current, !Task.isCancelled { callerIDError = localized("Couldn’t save that change. Check your access and try again.") }
            }
        }
    }

    private func refreshCurrentNumber() async {
        guard current, !Task.isCancelled else { return }
        do {
            _ = try await performAccountPhone(.load)
            if current, !Task.isCancelled { phoneError = nil }
        } catch {
            if current, !Task.isCancelled, !(error is CancellationError) {
                phoneError = localized("Phone verification is temporarily unavailable.")
            }
        }
        guard current, !Task.isCancelled, state.canReadCallerIDSelection, state.verifiedPhoneNumber != nil else { return }
        do { _ = try await state.refreshPhoneCallerIDSelection() }
        catch {
            if current, !Task.isCancelled, !(error is CancellationError) {
                callerIDError = localized("Your number is not available for caller ID.")
            }
        }
    }

    private func refresh() {
        guard current, operation == nil else { return }
        callerIDError = nil
        operation = Task {
            defer { operation = nil }
            await refreshCurrentNumber()
        }
    }
}

private struct CallerIDVerificationView: View {
    @Environment(AppState.self) private var state
    let context: AppState.CallerIDVerificationContext
    let verified: @MainActor () async -> Void
    private var current: Bool { state.isCurrentCallerIDVerification(context) }

    var body: some View {
        Form {
            if current {
                Section {
                    AccountPhoneSection(perform: { try await state.accountPhoneForCallerID($0, context: context) },
                        purpose: .callerID(context.number), onCallerIDVerified: verified)
                }
            }
        }
        .navigationTitle(localized("Verify your number"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("caller-id-verification")
    }
}



struct ChannelDetailsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let originatingTab: AppTab
    var presentedAsSheet = false

    private var content: some View {
        List {
            if let account = state.connection?.account {
                Section {
                    HStack(spacing: 14) {
                        AccountCommunityImage(account: account, size: 64)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.isCommunityContext ? account.name : personalSiteTitle(account, in: state))
                                .font(.headline)
                                .accessibilityValue(localized(account.pictureAssetID == nil ? "Illustration" : "Community photo"))
                                .accessibilityIdentifier("community-details-header")
                            if let origin = state.connection?.baseURL {
                                Link(destination: origin) {
                                    Text(verbatim: origin.absoluteString)
                                        .font(.subheadline)
                                        .textSelection(.enabled)
                                        .frame(minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel(localized("Channel address"))
                                .accessibilityValue(origin.absoluteString)
                                .accessibilityIdentifier("community-web-address")
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    CommunityShareLink()
                }
            }
            if state.isCommunityContext, state.connection != nil {
                if let member = state.member, state.isAuthenticated {
                    Section {
                        NavigationLink {
                            AccountNameView(originatingTab: originatingTab).id(state.sessionAuthorizationContextID)
                        } label: {
                            SwiftUI.Label(localized("Profile"), systemImage: "person.crop.circle")
                        }
                        .accessibilityIdentifier("edit-account-name-\(member.id)")
                        if state.canSignInOnWeb { BrowserSignInButton() }
                        if !state.phoneVerificationRequired, !state.accountPresentationUnavailable {
                            Button(localized("Direct messages"), systemImage: "bubble.left.and.bubble.right") {
                                state.cancelActivityPushNavigation()
                                state.selectedTab = .communityMessages
                                dismiss()
                            }
                            .accessibilityIdentifier("community-messages")
                        }
                        if state.canUsePersonalCustody {
                            NavigationLink {
                                ImportedCustodyConversations(fence: state.presentationPublicationFence())
                                    .id(state.sessionAuthorizationContextID)
                            } label: {
                                SettingsLabel(title: localized("Imported conversations"),
                                              symbol: "clock.arrow.circlepath", color: .blue)
                            }
                            .accessibilityIdentifier("account-imported-conversations")
                        }
                    }
                } else {
                    Section {
                        Button(localized("Sign in"), systemImage: "key.fill") {
                            state.showsAuthentication = true
                        }
                        .accessibilityIdentifier("show-sign-in")
                    }
                    AccountAccessSections().id(state.sessionAuthorizationContextID)
                }
            }
            if state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable,
               state.member?.systemLabels.contains(.manager) == true || state.isPendingFounder {
                Section {
                    NavigationLink {
                        CommunityManagementView(admittedUnder: state.presentationPublicationFence())
                    } label: {
                        SwiftUI.Label(localized("Manage Channel"), systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("manage-community")
                    if let scope = state.applicationAccessScope {
                        NavigationLink {
                            AppAccessView(scope: scope)
                        } label: {
                            SettingsLabel(title: localized("App access"), symbol: "key.viewfinder", color: .gray)
                        }
                        .accessibilityIdentifier("channel-app-access")
                    }
                }
            }
        }
        .navigationTitle(localized(presentedAsSheet ? "Community details" : "Channel Details"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("account-options")
        .toolbar {
            if presentedAsSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Done")) { dismiss() }
                        .accessibilityIdentifier("settings-close")
                }
            }
        }
    }

    var body: some View {
        Group {
            if presentedAsSheet { NavigationStack { content } }
            else { content }
        }
        .presentationDetents([.large])
        .sheet(isPresented: Binding(
            get: { state.groupInvitationsScope == state.personalPresentationScope && state.canManageGroupInvitations },
            set: { if !$0 { state.groupInvitationsScope = nil } }
        )) {
            if let scope = state.groupInvitationsScope { GroupInvitationsView(admittedScope: scope) }
        }
        .sheet(isPresented: Binding(get: { state.showsRecoveryEmail }, set: { state.showsRecoveryEmail = $0 })) {
            RecoveryEmailView()
        }
        .modifier(MediaEditingWorkspace())
    }
}

private struct AccountAccessSections: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsDisconnect = false
    @State private var confirmsDeletion = false
    private struct FullAccountDeletion {
        let owner: MemberIdentity
        let fence: AppState.PresentationPublicationFence
        let account: Account
    }
    @State private var fullAccountDeletion: FullAccountDeletion?
    @State private var deletionName = ""
    @State private var deletingAccount = false

    private var canDeleteFullAccount: Bool {
        !state.isCommunityContext && state.isAuthenticated && !state.accountPresentationUnavailable &&
            state.member?.systemLabels.contains(.manager) == true &&
            state.connection?.account?.id == state.currentMemberIdentity?.accountID
    }

    var body: some View {
        Group {
            if state.isAuthenticated {
                if !state.isCommunityContext, let owner = state.currentMemberIdentity {
                    Section {
                        NavigationLink {
                            PhoneNumberSettingsView(scope: state.personalPresentationScope, owner: owner)
                                .id(state.sessionAuthorizationContextID)
                        } label: {
                            if let number = state.verifiedPhoneNumber {
                                LabeledContent(localized("Verified phone number")) {
                                    PhoneNumberText(number: number).foregroundStyle(.secondary)
                                }
                            } else {
                                Text(localized("Phone number"))
                            }
                        }
                        .accessibilityIdentifier("change-phone-number")
                    } footer: {
                        if state.phoneRecoveryAvailable, state.verifiedPhoneNumber != nil {
                            Text(localized("A text message to this number restores your account."))
                        }
                    }
                }
                if !state.isCommunityContext && !state.accountLinks(for: .account).isEmpty {
                    Section {
                        NavigationLink {
                            BasstokPickerView(accountsOnly: true)
                        } label: {
                            SettingsLabel(title: localized("Other accounts"), symbol: "person.crop.rectangle.stack.fill", color: .indigo)
                        }
                        .accessibilityIdentifier("switch-basstok")
                    }
                }
            }
            Section {
                if state.isAuthenticated,
                   !state.isCommunityContext || state.member?.systemLabels.contains(.manager) != true {
                    if !state.isCommunityContext, state.hasCurrentAccountDeletionReceipt { AccountDeletionStatusButton() }
                    Button(localized(state.isCommunityContext ? "Leave community" : canDeleteFullAccount ? "Delete Account" : "Request account deletion"), role: .destructive) {
                        if canDeleteFullAccount, let owner = state.currentMemberIdentity, let account = state.connection?.account {
                            deletionName = ""
                            fullAccountDeletion = FullAccountDeletion(owner: owner,
                                fence: state.presentationPublicationFence(), account: account)
                        } else { confirmsDeletion = true }
                    }
                        .disabled(deletingAccount)
                        .accessibilityIdentifier("delete-account")
                }
                Button(localized("Remove from this device"), role: .destructive) { confirmsDisconnect = true }
                    .accessibilityIdentifier("disconnect-community")
            }
            .confirmationDialog(localized("Remove from this device?"), isPresented: $confirmsDisconnect, titleVisibility: .visible) {
                Button(localized("Remove from this device"), role: .destructive) {
                    Task {
                        if state.isAuthenticated { await state.signOut() }
                        else { await state.disconnect() }
                        dismiss()
                    }
                }
                Button(localized("Cancel"), role: .cancel) {}
            } message: {
                Text(localized(state.hasSavedAccess ? "This removes local access, not your account or its data." :
                    "This removes local access, not your account or its data. Unsaved access cannot be recovered."))
            }
            .confirmationDialog(localized(state.isCommunityContext ? "Leave this community?" : "Request account deletion?"), isPresented: $confirmsDeletion, titleVisibility: .visible) {
                Button(localized(state.isCommunityContext ? "Leave community" : "Request Account Deletion"), role: .destructive) {
                    Task { await state.requestAccountDeletion(); dismiss() }
                }
                Button(localized("Cancel"), role: .cancel) {}
            } message: {
                Text(localized("This requests deletion of your membership and associated data in this Account and prevents further access. Other Accounts are not affected. Limited records may be retained for legal, security, safety or dispute obligations."))
            }
            // The personal site's Account is
            // deleted through the existing Manager operation, never membership
            // deletion or a separate site-removal operation.
            .alert(localized("Delete Account?"), isPresented: Binding(
                get: { fullAccountDeletion != nil },
                set: { if !$0 { fullAccountDeletion = nil } }), presenting: fullAccountDeletion) { target in
                TextField(localized("Account name"), text: $deletionName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("delete-account-name")
                Button(localized("Delete Account"), role: .destructive) {
                    let submitted = deletionName
                    Task {
                        guard canDeleteFullAccount, state.canPublishPresentation(target.fence),
                              state.currentMemberIdentity == target.owner,
                              state.connection?.account?.id == target.account.id,
                              state.connection?.account?.name == target.account.name,
                              submitted == target.account.name, !deletingAccount else { return }
                        deletingAccount = true
                        defer { deletingAccount = false }
                        do { try await state.deleteCommunity(submitted, tracksStatus: true) }
                        catch is CancellationError {}
                        catch {
                            guard state.canPublishPresentation(target.fence),
                                  state.currentMemberIdentity == target.owner else { return }
                            state.notice = AppNotice(style: .error, title: localized("Couldn’t confirm deletion"),
                                message: error.localizedDescription, retryable: false)
                        }
                    }
                }
                .disabled(deletionName != target.account.name || deletingAccount)
                .accessibilityIdentifier("confirm-delete-account")
                Button(localized("Cancel"), role: .cancel) {}
            } message: { target in
                Text(localized("Permanently delete this Account and its stored data. Access ends on acceptance. Cleanup runs in the background and can take longer if storage is unavailable. Type {0} to confirm.", target.account.name))
            }
            .onChange(of: state.presentationPublicationFence()) { fullAccountDeletion = nil; deletionName = "" }
        }
    }


}

private struct AccountAboutView: View {
    @Environment(AppState.self) private var state

    private var version: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty else { return nil }
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty {
            return "\(version) (\(build))"
        }
        return version
    }

    var body: some View {
        List {
            Section {
                if let version {
                    LabeledContent(localized("Version")) {
                        Text(verbatim: version).textSelection(.enabled)
                            .accessibilityIdentifier("about-version")
                    }
                }
                NavigationLink(localized("Support")) { BasstokPolicyView(policy: .support) }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("about-support")
            }
            Section {
                NavigationLink(localized("Privacy policy")) { BasstokPolicyView(policy: .privacy) }
                    .accessibilityIdentifier("about-privacy")
                NavigationLink(localized("Terms of use")) { BasstokPolicyView(policy: .terms) }
                    .accessibilityIdentifier("about-terms")
                NavigationLink(localized("Legal notices")) { DependencyNotices() }
                    .accessibilityIdentifier("about-legal")
            } header: {
                Text(localized("Legal & Privacy")).textCase(nil)
            }
            .font(.body).foregroundStyle(.primary)
            if state.isAuthenticated, let safety = state.memberSafety,
               safety.acceptedTermsVersion != safety.requiredTermsVersion {
                Section {
                    Button(localized("Accept current Terms of Use")) {
                        Task { await state.acceptCurrentTerms() }
                    }
                    .accessibilityIdentifier("accept-terms")
                }
            }
        }
        .navigationTitle(localized("About"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum BasstokPolicy: String, Identifiable {
    case privacy = "/privacy", terms = "/terms", support = "/support", accountDeletion = "/account-deletion"
    var id: String { rawValue }
}

struct BasstokPolicyText: Decodable, Sendable {
    let path: String
    let title: String
    let body: String

    static func linkedBody(_ source: String) -> AttributedString {
        var text = memberMarkdown(source, baseURL: URL(string: "https://basstok.com"))
        for run in text.runs where run.link != nil {
            text[run.range].underlineStyle = .single
        }
        return text
    }

    static let documents: [BasstokPolicyText] = {
        guard let url = Bundle.main.url(forResource: "Policies", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let documents = try? JSONDecoder().decode([BasstokPolicyText].self, from: data) else { return [] }
        return documents
    }()
}

struct BasstokPolicyView: View {
    let policy: BasstokPolicy
    @State private var linkedPolicy: BasstokPolicy?

    private var document: BasstokPolicyText? {
        BasstokPolicyText.documents.first { $0.path == policy.rawValue }
    }

    var body: some View {
        ScrollView {
            if let document {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(document.body.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, paragraph in
                        if paragraph.hasPrefix("## ") {
                            Text(String(paragraph.dropFirst(3))).font(.footnote.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                        } else {
                            Text(BasstokPolicyText.linkedBody(paragraph))
                                .font(.footnote)
                                .textSelection(.enabled)
                        }
                    }
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            } else {
                ContentUnavailableView(localized("Couldn’t load this page"), systemImage: "doc.text")
            }
        }
        .navigationTitle(document?.title ?? localized("About"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("policy-" + policy.rawValue.dropFirst())
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == "https", url.host == "basstok.com", let selected = BasstokPolicy(rawValue: url.path) {
                linkedPolicy = selected
                return .handled
            }
            return .systemAction
        })
        .navigationDestination(item: $linkedPolicy) { BasstokPolicyView(policy: $0) }
    }
}

struct AppAccessView: View {
    private struct ApprovalSheet: Identifiable {
        let id = UUID()
        let review: AppState.ReviewedApplicationApproval?
    }

    @Environment(AppState.self) private var state
    @State private var scope: AppState.ApplicationAccessScope
    @State private var grants: [ApplicationGrant]?
    @State private var nextOffset: UInt64?
    @State private var loadID: UUID?
    @State private var error: String?
    @State private var approvalSheet: ApprovalSheet?
    @State private var approvalError: String?
    @State private var preparingApproval: Task<Void, Never>?

    init(scope: AppState.ApplicationAccessScope) {
        _scope = State(initialValue: scope)
    }

    private var permitted: Bool { state.permitsApplicationAccess(scope) }

    var body: some View {
        List {
            if permitted {
                Section {
                    Button(localized("Scan QR Code"), systemImage: "qrcode.viewfinder", action: scan)
                        .accessibilityIdentifier("app-access-connect")
                    PasteButton(payloadType: String.self) { pasteApprovalLink($0) }
                        .accessibilityLabel(localized("Paste approval link"))
                        .accessibilityIdentifier("app-access-paste")
                    if let approvalError { Text(approvalError).foregroundStyle(.secondary) }
                } footer: {
                    Text(localized("Paste a copied approval link or scan its QR code."))
                }
                Section(localized("Approved Apps")) {
                    if let grants {
                        if grants.isEmpty { Text(localized("No Apps have access.")).foregroundStyle(.secondary) }
                        ForEach(grants) { grant in
                            NavigationLink {
                                ApplicationGrantView(grant: grant, scope: scope, removed: { reloadAfterMutation(removing: grant.id) })
                            } label: {
                                Text(verbatim: grant.applicationName)
                            }
                            .accessibilityIdentifier("app-access-grant-\(grant.id)")
                        }
                        if let nextOffset {
                            Button(localized("Load more")) { Task { await load(offset: nextOffset) } }
                                .disabled(loadID != nil)
                        }
                    } else if error == nil {
                        ProgressView()
                    }
                    if let error {
                        Text(error)
                        Button(localized("Try again")) { Task { await load() } }.disabled(loadID != nil)
                    }
                }
            } else {
                Text(localized("Your access changed. Reopen App access from channel info."))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(localized("App access"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $approvalSheet) { sheet in
            ApplicationApprovalView(scope: scope, initialReview: sheet.review) { reloadAfterMutation() }
        }
        .onDisappear { preparingApproval?.cancel() }
        .onChange(of: permitted) { _, permitted in
            if !permitted {
                preparingApproval?.cancel()
                approvalSheet = nil
                approvalError = nil
                grants = nil
                nextOffset = nil
                loadID = nil
            }
        }
    }

    private func scan() {
        guard permitted, preparingApproval == nil, approvalSheet == nil else { return }
        approvalError = nil
        preparingApproval = Task {
            defer { preparingApproval = nil }
            await QRCodeScannerView.requestCameraAccess()
            guard permitted, !Task.isCancelled else { return }
            approvalSheet = ApprovalSheet(review: nil)
        }
    }

    private func pasteApprovalLink(_ values: [String]) {
        guard permitted, preparingApproval == nil, approvalSheet == nil,
              values.count == 1, let value = values.first else { return }
        approvalError = nil
        preparingApproval = Task {
            defer { preparingApproval = nil }
            do {
                let command = try ApplicationApprovalCommand.parse(value.trimmingCharacters(in: .whitespacesAndNewlines))
                let review = try await state.inspectApplicationApproval(command, scope: scope)
                guard permitted, !Task.isCancelled else { return }
                approvalSheet = ApprovalSheet(review: review)
            } catch {
                guard permitted, !Task.isCancelled else { return }
                approvalError = applicationApprovalInspectionMessage(error)
            }
        }
    }

    private func reloadAfterMutation(removing grantID: String? = nil) {
        guard permitted else { return }
        if let grantID { grants?.removeAll { $0.id == grantID } }
        nextOffset = nil
        loadID = nil
        Task { await load() }
    }

    private func load(offset: UInt64 = 0) async {
        guard permitted, loadID == nil else { return }
        let id = UUID()
        loadID = id
        error = nil
        defer { if loadID == id { loadID = nil } }
        do {
            let page = try await state.applicationGrants(offset: offset, scope: scope)
            guard permitted, loadID == id, !Task.isCancelled else { return }
            if offset == 0 { grants = page.items }
            else {
                let seen = Set(grants?.map(\.id) ?? [])
                grants?.append(contentsOf: page.items.filter { !seen.contains($0.id) })
            }
            nextOffset = page.nextOffset
        } catch {
            guard permitted, loadID == id, !Task.isCancelled else { return }
            if (error as? BasstokAPIError)?.status == 403 {
                grants = nil
                nextOffset = nil
            }
            self.error = localized("Couldn’t load App access. Try again.")
        }
    }
}

private struct ApplicationGrantView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let grant: ApplicationGrant
    let scope: AppState.ApplicationAccessScope
    let removed: () -> Void
    @State private var removing = false
    @State private var confirmsRemoval = false
    @State private var error: String?

    private var permitted: Bool { state.permitsApplicationAccess(scope) }

    var body: some View {
        Form {
            if permitted {
                Section {
                    if let date = try? Date.ISO8601FormatStyle().parse(grant.createdAt) {
                        LabeledContent(localized("Approved")) { Text(date, style: .date) }
                    }
                    Button(role: .destructive) {
                        confirmsRemoval = true
                    } label: {
                        InlineActionProgressLabel(localized("Remove access"), isRunning: removing)
                    }
                    .disabled(removing)
                    .accessibilityIdentifier("app-access-remove")
                    if let error { Text(error) }
                } footer: {
                    Text(localized("Removing access stops future automation. Previous contributions stay."))
                }
            } else {
                Text(localized("Your access changed. Reopen App access from channel info."))
            }
        }
        .navigationTitle(permitted ? grant.applicationName : localized("App access"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(removing)
        .confirmationDialog(localized("Remove access to {0}?", grant.applicationName),
            isPresented: $confirmsRemoval, titleVisibility: .visible) {
            Button(localized("Remove access"), role: .destructive) {
                Task { await remove() }
            }
            .accessibilityIdentifier("app-access-confirm-remove")
        }
        .onChange(of: permitted) { _, permitted in
            if !permitted { confirmsRemoval = false }
        }
    }

    private func remove() async {
        guard permitted, !removing else { return }
        removing = true
        error = nil
        defer { removing = false }
        do {
            try await state.revokeApplicationGrant(grant, scope: scope)
            guard permitted else { return }
            removed()
            dismiss()
        } catch {
            if permitted { self.error = localized("Couldn’t confirm that access was removed. Go back and refresh App access.") }
        }
    }
}

private func applicationApprovalInspectionMessage(_ error: Error) -> String {
    switch error {
    case ApplicationApprovalCommand.Failure.invalidCode:
        localized("Use a Basstok App approval link or QR code.")
    case ApplicationApprovalCommand.Failure.differentAccount:
        localized("This request is for a different channel. Open App access from that channel’s info.")
    default:
        localized("Couldn’t check this request. Ask the App for a new approval link or QR code.")
    }
}

private struct ApplicationApprovalView: View {
    private enum Stage {
        case scanning, inspecting
        case review(AppState.ReviewedApplicationApproval), approving(AppState.ReviewedApplicationApproval)
        case failed(String)
    }

    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let scope: AppState.ApplicationAccessScope
    let refreshGrants: () -> Void
    @State private var stage: Stage
    @State private var operation: Task<Void, Never>?

    init(scope: AppState.ApplicationAccessScope, initialReview: AppState.ReviewedApplicationApproval?,
         refreshGrants: @escaping () -> Void) {
        self.scope = scope
        self.refreshGrants = refreshGrants
        _stage = State(initialValue: initialReview.map(Stage.review) ?? .scanning)
    }

    private var permitted: Bool { state.permitsApplicationAccess(scope) }

    private var isApproving: Bool {
        if case .approving = stage { return true }
        return false
    }

    var body: some View {
        Group {
            switch stage {
            case .scanning, .inspecting:
                QRCodeScannerView(purpose: .appApproval,
                    received: received, cancelled: { dismiss() })
            case .review(let approval), .approving(let approval):
                review(approval)
            case .failed(let message):
                approvalForm {
                    Section {
                        Text(message)
                        if permitted { Button(localized("Scan again")) { stage = .scanning } }
                    }
                }
            }
        }
        .interactiveDismissDisabled(isApproving)
        .onDisappear { operation?.cancel() }
    }

    private func review(_ approval: AppState.ReviewedApplicationApproval) -> some View {
        let inspection = approval.inspection
        return approvalForm {
            Section {
                LabeledContent(localized("App"), value: inspection.applicationName)
                    .accessibilityIdentifier("app-approval-app")
                LabeledContent(localized("Account"), value: inspection.accountName)
                    .accessibilityIdentifier("app-approval-account")
                LabeledContent(localized("Label"), value: inspection.labelName)
                    .accessibilityIdentifier("app-approval-label")
            } footer: {
                Text(inspection.createTopics == true
                     ? localized("Approving lets this App read and publish stories with this Label and create new Topics.")
                     : localized("Approving lets this App read and publish stories only in this Label."))
                    .accessibilityIdentifier("app-approval-permission")
            }
        } confirmation: {
            Button { approve(approval) } label: {
                InlineActionProgressLabel(localized("Approve"), isRunning: isApproving)
            }
            .disabled(isApproving || !permitted || scenePhase != .active)
            .accessibilityIdentifier("app-approval-approve")
        }
    }

    private func approvalForm<Content: View, Confirmation: View>(
        @ViewBuilder content: () -> Content, @ViewBuilder confirmation: () -> Confirmation
    ) -> some View {
        NavigationStack {
            Form(content: content)
                .navigationTitle(localized("App access"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Cancel")) { dismiss() }
                            .disabled(isApproving)
                            .accessibilityIdentifier("app-approval-cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) { confirmation() }
                }
        }
    }

    private func approvalForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        approvalForm(content: content) { EmptyView() }
    }

    private func received(_ text: String) {
        guard case .scanning = stage, permitted else { return }
        stage = .inspecting
        operation = Task {
            do {
                let command = try ApplicationApprovalCommand.parse(text)
                let approval = try await state.inspectApplicationApproval(command, scope: scope)
                guard permitted, !Task.isCancelled else { return }
                stage = .review(approval)
            } catch {
                guard permitted, !Task.isCancelled else { return }
                stage = .failed(applicationApprovalInspectionMessage(error))
            }
        }
    }

    private func approve(_ approval: AppState.ReviewedApplicationApproval) {
        guard case .review = stage, permitted, scenePhase == .active else { return }
        stage = .approving(approval)
        operation = Task {
            do {
                try await state.approveApplication(approval)
                guard permitted, !Task.isCancelled else { return }
                refreshGrants()
                dismiss()
            } catch {
                if permitted, !Task.isCancelled {
                    refreshGrants()
                    stage = .failed(localized("Couldn’t confirm approval. Check App access before using a new request."))
                }
            }
        }
    }
}
