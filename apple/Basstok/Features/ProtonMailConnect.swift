import Observation
import SafariServices
import SwiftUI
import UIKit


// Native reference: Mail > Add Account. Ordinary Form fields, system Safari for
// Proton's own verification, standard Cancel/Done and secure challenge entry.
// Basstok departure: optional forwarding guidance before the historical copy.
struct ProtonMailConnectView: View {
    let mailbox: Mailbox?
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var status: ProtonConnectStatus?
    @State private var username = ""
    @State private var password = ""
    @State private var pendingPassword = ""
    @State private var pendingUsername: String?
    @State private var submittedLogin = false
    @State private var answeredChallenge: String?
    @State private var requestGeneration = UUID()
    @State private var challenge = ""
    @State private var publication: ProtonPublicationKey?
    @State private var uncertain = false
    @State private var failed = false
    @State private var busy = false
    @State private var verification: Verification?
    @State private var admission: ProtonConnectAdmission?
    @State private var managed: ManagedEmailState?
    @State private var checkingDestination = false
    @State private var destinationFailed = false
    @State private var domainClaims: [DNSClaim] = []
    struct Verification: Identifiable { let id = UUID(); let url: URL }

    var body: some View {
        Form {
            if uncertain {
                Section {
                    Text(localized("Couldn’t confirm whether your mail was copied."))
                    if status != nil { Button(localized("Check")) { Task { await checkPublication() } }.disabled(busy).accessibilityIdentifier("proton-check") }
                }
            } else if failed {
                Section { Text(localized("Proton Mail couldn’t be connected. Your original mail is unchanged.")) }
            } else if showsSignIn {
                inputFields(.username)
            } else if let status {
                switch status.phase {
                case .waiting:
                    Section { ProgressView(localized("Signing in…")) }
                case let .pending(input, identifier):
                    if answeredChallenge == identifier || input == .username && submittedLogin || input == .password && !pendingPassword.isEmpty {
                        Section { ProgressView(localized("Signing in…")) }
                    } else { inputFields(input) }
                case .queued:
                    Section {
                        ProgressView(localized("Queued")).accessibilityIdentifier("proton-queued")
                        Text(localized("Your mail will be copied automatically when space is available. You can close this screen."))
                    }
                case .authenticationLost:
                    Section { Text(localized("Your Proton sign-in expired or the connection was interrupted. Connect again to copy your mail.")) }
                case let .copying(stage, percent): copyProgress(stage, percent: percent)
                case let .completed(receipt):
                    Section {
                        SwiftUI.Label(localized("Copy complete"), systemImage: "checkmark.circle.fill").accessibilityIdentifier("proton-completed")
                        LabeledContent(localized("Messages copied"), value: receipt.created.formatted())
                        if receipt.alreadyCopied > 0 {
                            LabeledContent(localized("Already in Basstok"), value: receipt.alreadyCopied.formatted())
                        }
                        Text(receipt.created == 0 ? localized("No new mail to copy.") : localized("New mail was copied to Basstok."))
                        Text(localized("Copying doesn’t set up or confirm forwarding. Keep Proton active while you check new arrivals and copied mail in Basstok. Some messages may appear twice."))
                    }
                case .failed: Section { Text(localized("Proton Mail couldn’t be connected. Your original mail is unchanged.")) }
                case .cancelled: Section { Text(localized("Connection cancelled.")) }
                case .unconfirmed: Section { Text(localized("Couldn’t confirm whether your mail was copied.")) }
                }
            } else { Section { ProgressView(localized("Signing in…")) } }
            if showsSignIn {
                forwardingGuide
                if let mailbox = admission?.mailbox, !domainClaims.isEmpty {
                    DomainMailConnectSection(mailbox: mailbox, claims: domainClaims)
                }
            }
            if isAdmitted && !isFinished, let status {
                Section { Button(localized("Cancel Copy"), role: .destructive) { Task { await perform(.cancel(status.attemptID)) } }.disabled(busy) }
            }
            Section {} footer: {
                Text(localized("Your sign-in is sent securely to Basstok and used only for this connection. Basstok copies your mail; originals stay in Proton. Connect again to copy new mail. If Proton needs you to sign in again, we’ll let you know."))
            }
        }
        .navigationTitle(localized("Proton Mail"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await checkDestination() }
        .toolbar {
            if isFinished || isAdmitted {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Done")) { Task { await close() } }.disabled(busy).accessibilityIdentifier("proton-done")
                        .modifier(ProtonConnectTestProbe(value: testProbeValue))
                }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Cancel")) { Task { await close() } }.disabled(busy).accessibilityIdentifier("proton-cancel")
                        .modifier(ProtonConnectTestProbe(value: testProbeValue))
                }
            }
        }
        .interactiveDismissDisabled(!isFinished && !isAdmitted)
        .sheet(item: $verification) { SafariVerification(url: $0.url) }
        .task {
            let fence = state.presentationPublicationFence()
            do {
                let ownerMailbox: Mailbox
                if let mailbox { ownerMailbox = mailbox }
                else { ownerMailbox = try await state.personalPresentation.mailbox.loadMailbox() }
                guard !Task.isCancelled, state.canPublishPresentation(fence),
                      let owner = ProtonConnectAdmission(state: state, mailbox: ownerMailbox) else { return }
                admission = owner
                if status == nil { await perform(.begin) }
            } catch {
                if !Task.isCancelled, state.canPublishPresentation(fence) { eraseSecrets(); failed = true }
                return
            }
            while !Task.isCancelled && current {
                try? await Task.sleep(for: .seconds(2))
                guard scenePhase == .active, !busy, !isFinished, let status else { continue }
                await perform(.poll(status.attemptID))
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await checkDestination()
        }
        .task(id: admission?.mailbox.id) {
            guard let mailbox = admission?.mailbox, current else { return }
            await checkDestination()
            let context = state.sessionAuthorizationContextID
            let fence = state.presentationPublicationFence()
            do {
                let value = try await state.dnsClaims()
                guard context == state.sessionAuthorizationContextID, state.canPublishPresentation(fence),
                      mailbox.owner == state.currentMemberIdentity, !Task.isCancelled else { return }
                domainClaims = value.claims.filter {
                    ($0.state == .verified || $0.state == .published) && $0.apex != "basstok.com" && !$0.apex.hasSuffix(".basstok.com")
                }
            } catch { /* Optional domain setup leaves the copy-only journey available. */ }
        }
        .onChange(of: scenePhase) { if scenePhase != .active { eraseSecrets() } }
        .onChange(of: state.personalPresentationScope) { verification = nil; managed = nil; domainClaims = []; eraseSecrets(); dismiss() }
        .onChange(of: state.sessionAuthorizationContextID) { verification = nil; managed = nil; domainClaims = []; eraseSecrets(); dismiss() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { verification = nil; managed = nil; domainClaims = []; eraseSecrets(); dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { verification = nil; managed = nil; domainClaims = []; eraseSecrets(); dismiss() }
        }
        .onDisappear {
            requestGeneration = UUID()
            eraseSecrets()
            // Safari is a child presentation, not abandonment.
            if verification == nil, !isFinished, !isAdmitted, let admission, let status {
                Task { _ = try? await admission.request(.cancel(status.attemptID), state: state) }
            }
        }
        .accessibilityIdentifier("proton-connect")
    }

    private var current: Bool {
        admission?.isCurrent(in: state) ?? false
    }
    private var isAdmitted: Bool {
        guard let status else { return false }
        switch status.phase { case .queued, .copying: return true; default: return false }
    }
    private var isFinished: Bool { uncertain || failed || status?.phase.terminal == true }
    private var showsSignIn: Bool {
        guard !submittedLogin, !failed, !uncertain else { return false }
        switch status?.phase {
        case nil, .waiting, .pending(.username, _): return true
        default: return false
        }
    }
    private var destinationAddress: String? {
        guard let mailbox = admission?.mailbox, managed?.mailboxID == mailbox.id else { return nil }
        return managed?.address
    }

    @ViewBuilder private func copyProgress(_ stage: ProtonCopyStage, percent: Int?) -> some View {
        let title = switch stage {
        case .downloading: localized("Downloading from Proton")
        case .preparing: localized("Preparing messages")
        case .uploading: localized("Uploading to Basstok")
        case .publishing: localized("Saving to your mailbox")
        }
        Section {
            if let percent {
                ProgressView(value: Double(percent), total: 100) {
                    Text(title)
                } currentValueLabel: {
                    Text(Double(percent) / 100, format: .percent)
                }.accessibilityIdentifier("proton-copy-progress")
            } else {
                ProgressView(title).accessibilityIdentifier("proton-copy-progress")
            }
        }
    }
    private var destinationReadiness: String {
        if destinationFailed { return localized("Couldn’t check") }
        guard let managed else { return localized("Loading") }
        return localized(destinationAddress != nil && managed.canReceive ? "Ready" : "Not ready")
    }

    @ViewBuilder private var forwardingGuide: some View {
        Section {
            Text(localized("Moving to Basstok? Set up forwarding first so new email can arrive while your existing mail is copied."))
            LabeledContent(localized("Basstok Email")) {
                Text(verbatim: destinationAddress ?? localized(managed == nil ? "Not available yet" : "Not assigned"))
                    .textSelection(.enabled)
            }.accessibilityIdentifier("proton-forwarding-destination")
            LabeledContent(localized("Receiving"), value: destinationReadiness)
                .accessibilityIdentifier("proton-forwarding-receiving")
            if let address = destinationAddress {
                Button(localized("Copy Address"), systemImage: "doc.on.doc") {
                    guard current else { return }
                    UIPasteboard.general.string = address
                }.accessibilityIdentifier("proton-copy-address")
            }
            if destinationFailed || managed?.canReceive == false || (managed != nil && destinationAddress == nil) {
                Text(localized("Wait until Basstok is ready to receive email before requesting forwarding. You can still copy existing mail."))
                Button(localized("Check Again")) { Task { await checkDestination() } }
                    .disabled(checkingDestination).accessibilityIdentifier("proton-forwarding-refresh")
            }
            DisclosureGroup(localized("Set Up Forwarding")) {
                Text(localized("Forwarding requires a paid Proton Mail plan. In Proton, go to Settings → All settings → Forward and auto-reply → Add forwarding rule."))
                Text(localized("Choose your Proton address in Forward from and the Basstok address above in Forward to. Leave conditions empty to forward all mail, then request the confirmation email. Repeat for other Proton addresses you use."))
                Button(localized("Open Proton Settings")) {
                    verification = Verification(url: URL(string: "https://account.proton.me/mail/auto-reply")!)
                }.accessibilityIdentifier("proton-forwarding-settings")
                Button(localized("Proton’s Forwarding Guide")) {
                    verification = Verification(url: URL(string: "https://proton.me/support/email-forwarding")!)
                }.accessibilityIdentifier("proton-forwarding-help")
                Text(localized("In Basstok’s Inbox, open Proton’s confirmation email and tap Accept forwarding. Check that a new email arrives in Basstok before copying. Keep Proton active while you check new arrivals and copied mail."))
                    .accessibilityIdentifier("proton-forwarding-confirmation")
                Text(localized("Forwarding outside Proton turns off end-to-end encryption for mail to and from the selected Proton address. Mail already forwarded into Proton can’t be forwarded again."))
                Text(localized("Opening settings or finishing a copy doesn’t confirm forwarding. Some messages may appear twice."))
            }
        } header: { Text(localized("Optional forwarding")) }
          footer: { Text(localized("Forwarding is optional. On a free plan, or to copy only, use Copy Existing Email. Copying doesn’t keep new mail in sync.")) }
    }

    @MainActor private func checkDestination() async {
        guard let mailbox = admission?.mailbox, current, !checkingDestination else { return }
        let scope = state.personalPresentationScope
        if managed == nil, let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: scope),
           saved.mailbox.locator == mailbox.locator, saved.mailbox.owner == mailbox.owner {
            managed = saved.managed
        }
        checkingDestination = true
        defer { checkingDestination = false }
        do {
            let value = try await state.managedEmail()
            guard current, !Task.isCancelled else { return }
            guard value.mailboxID == nil || value.mailboxID == mailbox.id else { throw BasstokTransportError.invalidResponse }
            managed = value; destinationFailed = false
            state.personalPresentation.mailbox.storeMailboxAccounts(mailbox: mailbox, scope: scope, managed: value)
        } catch {
            guard current, !Task.isCancelled else { return }
            destinationFailed = true
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                managed = nil; state.personalPresentation.mailbox.discardMailboxAccounts()
            }
        }
    }

    @ViewBuilder private func inputFields(_ input: ProtonConnectInput) -> some View {
        switch input {
        case .username:
            Section(localized("Copy existing email")) {
                TextField(localized("Username"), text: $username).textContentType(.username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("proton-username")
                SecureField(localized("Password"), text: $password).textContentType(.password).accessibilityIdentifier("proton-password")
            }
            Section {
                Button(localized("Copy Existing Email")) {
                    pendingUsername = username
                    pendingPassword = password
                    username = ""; password = ""; submittedLogin = true
                    Task { await sendSubmittedLogin() }
                }.disabled(busy || username.isEmpty || password.isEmpty).accessibilityIdentifier("proton-sign-in")
            }
        case .password, .mailboxPassword, .totp:
            Section {
                SecureField(localized(input == .totp ? "Verification Code" : input == .mailboxPassword ? "Mailbox Password" : "Password"), text: $challenge)
                    .textContentType(input == .totp ? .oneTimeCode : .password)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("proton-challenge")
                Button(localized("Continue")) { let value = challenge; challenge = ""; Task { await answer(value) } }
                    .disabled(busy || challenge.isEmpty).accessibilityIdentifier("proton-continue")
            }
        case let .humanVerification(url):
            Section {
                Button(localized("Verify with Proton")) { verification = Verification(url: url) }
                Button(localized("Continue")) { Task { await answer("") } }.disabled(busy)
            } footer: { Text(localized("Complete Proton’s verification, then return here and continue.")) }
        }
    }
    private var secretsClear: Bool { password.isEmpty && pendingPassword.isEmpty && challenge.isEmpty }
    private var testProbeValue: String {
        ""
    }
    private func eraseSecrets() {
        if pendingUsername != nil { submittedLogin = false }
        username = ""; password = ""; pendingUsername = nil; pendingPassword = ""; challenge = ""
    }

    @MainActor private func answer(_ value: String) async {
        guard let status, case let .pending(_, identifier) = status.phase else { return }
        answeredChallenge = identifier
        await perform(.challenge(attempt: status.attemptID, challenge: identifier, value: value))
    }

    @MainActor private func sendSubmittedLogin() async {
        guard current, !busy, let status, case let .pending(input, identifier) = status.phase,
              identifier != answeredChallenge else { return }
        if input == .username, let value = pendingUsername {
            pendingUsername = nil
            await answer(value)
        } else if input == .password, !pendingPassword.isEmpty {
            let value = pendingPassword
            pendingPassword = ""
            await answer(value)
        }
    }

    @MainActor private func perform(_ action: ProtonConnectAction) async {
        guard current, !busy, let admission else { return }
        // A background read leaves controls interactive. A newer user action
        // invalidates an outstanding poll before it can publish stale state.
        let interactive: Bool
        switch action {
        case .poll, .begin: interactive = false
        case .challenge, .cancel: interactive = true
        }
        if interactive { requestGeneration = UUID(); busy = true }
        let generation = requestGeneration
        defer { if interactive && generation == requestGeneration { busy = false } }
        do {
            let result = try await admission.request(action, state: state)
            guard current, generation == requestGeneration, !Task.isCancelled,
                  status == nil || status?.attemptID == result.attemptID else { return }
            if status != result { status = result }
            if case let .unconfirmed(key) = result.phase { publication = key ?? publication; uncertain = true }
            if result.phase.terminal || isAdmitted { eraseSecrets() }
        } catch {
            guard current, generation == requestGeneration, !Task.isCancelled else { return }
            if case .poll = action, let error = error as? URLError,
               [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) { return }
            eraseSecrets()
            uncertain = status != nil || publication != nil
            failed = !uncertain
        }
        if interactive { busy = false }
        if !failed && !uncertain { await sendSubmittedLogin() }
    }
    @MainActor private func checkPublication() async {
        guard current, !busy, let status, let admission else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await admission.request(.poll(status.attemptID), state: state)
            guard current, result.attemptID == status.attemptID else { return }
            self.status = result
            if case .unconfirmed = result.phase {
                let proof = try await admission.receipt(snapshotID: status.attemptID, state: state)
                guard current, proof.key.snapshotID == status.attemptID, publication.map({ $0 == proof.key }) ?? true else { return }
                self.status = .init(attemptID: status.attemptID, phase: .completed(proof))
            }
            uncertain = false
            eraseSecrets()
        } catch { /* A missing/failed read never proves that publication did not happen. */ }
    }
    @MainActor private func close() async {
        guard current else { eraseSecrets(); dismiss(); return }
        if !isFinished && !isAdmitted, let status {
            await perform(.cancel(status.attemptID))
            if uncertain { return }
        }
        requestGeneration = UUID(); eraseSecrets(); dismiss()
    }
}
private struct SafariVerification: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

// Test-only counts and clear/not-clear facts on the existing close control.
// No secret text or provider output is exposed or retained.
private struct ProtonConnectTestProbe: ViewModifier {
    let value: String
    func body(content: Self.Content) -> some View {
        content
    }
}

// The same native Mail setup
// workspace owns a small optional domain task. Actual DNS claims supply the
// choices; a Proton username or assigned Basstok address supplies no authority.
private struct DomainMailConnectSection: View {
    let mailbox: Mailbox
    let claims: [DNSClaim]
    @Environment(AppState.self) private var state
    @State private var selected: String
    @State private var mail: DomainMailState?
    @State private var addresses = ""
    @State private var busy = false
    @State private var failed = false
    @State private var confirmation: Switch?
    private struct Switch {
        let claim: DNSClaim
        let input: DomainMailSwitchInput
        let authorization: UUID
    }
    init(mailbox: Mailbox, claims: [DNSClaim]) {
        self.mailbox = mailbox
        self.claims = claims
        _selected = State(initialValue: claims.count == 1 ? claims[0].id : "")
    }
    private var claim: DNSClaim? { claims.first { $0.id == selected } }
    private var enteredAddresses: [String] {
        addresses.components(separatedBy: .whitespacesAndNewlines.union(.init(charactersIn: ","))).filter { !$0.isEmpty }
    }
    private var canSwitch: Bool {
        guard let claim, let mail, mail.claimID == claim.id, mail.generation == claim.generation,
              !failed, !busy, mail.canSwitch, !enteredAddresses.isEmpty,
              enteredAddresses.count <= 8, Set(enteredAddresses).count == enteredAddresses.count else { return false }
        return enteredAddresses.allSatisfy { newMessageEmailAddress($0) == $0 && $0.hasSuffix("@" + claim.apex) }
    }
    var body: some View {
        Section {
            DisclosureGroup(localized("Use Your Domain")) {
                Picker(localized("Domain"), selection: $selected) {
                    if claims.count > 1 { Text(localized("Choose a domain")).tag("") }
                    ForEach(claims) { Text(verbatim: $0.apex).tag($0.id) }
                }.disabled(busy).accessibilityIdentifier("proton-mail-domain")
                    .onChange(of: selected) { mail = nil; addresses = ""; failed = false }
                    .task(id: selected) {
                        if let claim { await perform(.read, claim: claim, context: state.sessionAuthorizationContextID) }
                    }
                if let claim {
                    TextField(localized("Email addresses"), text: $addresses, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.emailAddress)
                        .disabled(busy).accessibilityIdentifier("proton-mail-domain-addresses")
                    Text(verbatim: "List every address you need at \(claim.apex), separated by commas. These addresses will deliver to your private Basstok Inbox. Addresses without a prepared Basstok destination will be rejected.")
                    if let mail {
                        LabeledContent(localized("Receiving service"), value: localized(mail.receivingAvailable ? "Available" : "Unavailable"))
                        LabeledContent(localized("Incoming DNS"), value: sourceTitle(mail.source))
                        if mail.pendingDNS { Text(localized("A DNS change needs checking before another switch.")) }
                        ForEach(mail.addresses) { address in
                            VStack(alignment: .leading) {
                                Text(verbatim: address.address)
                                Text(localized(address.canReceive ? "Receiving route ready" : "Receiving route not ready"))
                                Text(localized(address.outgoing.map { $0.canSend ? "Outgoing email configured" : "Outgoing email unavailable" }
                                    ?? "Outgoing email not configured"))
                                if let sender = address.outgoing {
                                    LabeledContent(localized("Send using"), value: senderTitle(sender))
                                }
                                if let time = address.recentReceivedAtMS {
                                    LabeledContent(localized("Recent incoming email")) {
                                        Text(Date(timeIntervalSince1970: Double(time) / 1000), style: .date)
                                    }
                                }
                            }
                        }
                        if let observation = mail.publicMX { Text(mxTitle(observation)) }
                    }
                    if failed { Text(localized("Couldn’t confirm incoming mail settings. Check again before switching.")) }
                    Button(localized("Check Incoming Mail")) {
                        let context = state.sessionAuthorizationContextID
                        Task { await perform(.check, claim: claim, context: context) }
                    }.disabled(busy).accessibilityIdentifier("proton-mail-domain-check")
                    Button(localized("Switch Incoming Mail to Basstok")) {
                        guard canSwitch, let mail else { return }
                        confirmation = Switch(claim: claim, input: .init(generation: mail.generation,
                            sourceRevision: mail.sourceRevision, addresses: enteredAddresses),
                            authorization: state.sessionAuthorizationContextID)
                    }.disabled(!canSwitch).accessibilityIdentifier("proton-mail-domain-switch")
                    Text(localized("This switches incoming mail only. It doesn’t configure outgoing email or change SPF, DKIM or DMARC. Keep Proton and any forwarding active while you check delivery and copy your history."))
                    Text(localized("DNS changes take time to reach other mail servers. A ready receiving service or observed MX record isn’t a test email. Send a test from another address, check your Basstok Inbox, then use Copy Existing Email below."))
                }
            }
        }
        .confirmationDialog(localized("Switch incoming mail to Basstok?"), isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible,
            presenting: confirmation) { action in
            Button(localized("Switch Incoming Mail")) {
                Task { await perform(.switchIncoming(action.input), claim: action.claim, context: action.authorization) }
            }
            Button(localized("Cancel"), role: .cancel) {}
        } message: { action in
            Text(verbatim: "All incoming mail for \(action.claim.apex) will go to Basstok. Prepare these addresses in your Inbox: \(action.input.addresses.joined(separator: ", ")). This does not configure outgoing email or close Proton.")
        }
        .onChange(of: state.personalPresentationScope) { clear() }
        .onChange(of: state.sessionAuthorizationContextID) { clear() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clear() }
    }
    @MainActor private func perform(_ action: DomainMailAction, claim: DNSClaim, context: UUID) async {
        guard !busy, context == state.sessionAuthorizationContextID, mailbox.owner == state.currentMemberIdentity else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await state.domainMail(claim, mailbox: mailbox, action: action, context: context)
            guard selected == claim.id, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
            mail = result; failed = false
            if addresses.isEmpty { addresses = result.addresses.map(\.address).joined(separator: ", ") }
        } catch {
            guard selected == claim.id, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
            failed = true
        }
    }
    private func clear() { mail = nil; addresses = ""; confirmation = nil; selected = ""; failed = false }
    private func sourceTitle(_ source: DomainMailState.Source) -> String {
        switch source {
        case .proton: localized("Proton Mail")
        case .basstok: localized("Basstok records saved")
        case .switching: localized("Switch needs completing")
        case .unsupported: localized("Not available for this switch")
        }
    }
    private func mxTitle(_ observation: EmailDNSObservation.Status) -> String {
        switch observation {
        case .matched: localized("Basstok MX observed. Check actual email delivery in your Inbox.")
        case .different, .notFound: localized("Basstok MX not observed yet. Keep Proton active and check again.")
        case .unavailable: localized("Couldn’t check public MX records. Keep Proton active.")
        }
    }
    private func senderTitle(_ sender: EmailSending.Sender) -> String {
        switch sender.method {
        case .smtp: sender.smtp?.host ?? localized("SMTP")
        case .google: localized("Google")
        case .microsoft: localized("Microsoft")
        case .basstok: localized("Basstok")
        }
    }
}
