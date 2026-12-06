import Foundation
import SwiftUI

struct WebsitePushStatus: Decodable, Sendable { let state: String }


struct WebsiteNativeSignInInput: Encodable, Sendable {
    let generation: String
    let consent_version = "website-server-sign-in-1"
    let url: String
    let username: String
    let password: String
    let code: String
}

struct WebsiteNativeSignInResponse: Decodable, Sendable {
    let state: String
    let page: WebsiteReaderPage?
}

struct WebsiteNativeSignInState: Equatable {
    enum Phase: Equatable { case password, verification, expired, unconfirmed, unsupported, website, complete }
    private(set) var phase = Phase.password
    private(set) var failure: String?

    var statusTitle: String {
        switch phase {
        case .password: "Sign-in incomplete"
        case .verification: "Verification code needed"
        case .expired: "Sign-in expired"
        case .unconfirmed: "Sign-in not confirmed"
        case .unsupported: "Post or message link needed"
        case .website: "Website check needed"
        case .complete: "Signed in"
        }
    }

    mutating func receive(_ response: WebsiteNativeSignInResponse) throws {
        guard (response.state == "ready") == (response.page != nil) else { throw BasstokTransportError.invalidResponse }
        failure = nil
        switch response.state {
        case "ready":
            guard response.page?.verifiedSourceName != nil else { throw BasstokTransportError.invalidResponse }
            phase = .complete
        case "needs_code": phase = .verification
        case "invalid_code":
            phase = .verification
            failure = localized("The website did not accept that code. Check your authenticator and try again.")
        case "needs_password":
            phase = .password
            failure = localized("The website did not accept sign-in. Check your details or use website sign-in.")
        case "expired": phase = .expired
        case "needs_interaction": phase = .website
        case "unsupported": phase = .unsupported
        default: throw BasstokTransportError.invalidResponse
        }
    }

    mutating func uncertain() {
        phase = .unconfirmed
        failure = localized("Check the website address or try website sign-in. Basstok won’t resend your password or code automatically.")
    }

    mutating func receiveBrowserPage(_ page: WebsiteReaderPage) throws {
        if page.state == .ready {
            try receive(.init(state: "ready", page: page))
            return
        }
        guard page.messages.isEmpty, page.entries.isEmpty, page.title.isEmpty, page.source_name == nil else { throw BasstokTransportError.invalidResponse }
        switch page.state {
        case .needsInteraction: try receive(.init(state: "needs_interaction", page: nil))
        case .unsupported: try receive(.init(state: "unsupported", page: nil))
        case .needsSignIn:
            phase = .unconfirmed
            failure = localized("You’re not signed in yet. Sign in on the website, then tap Done to check.")
        case .unavailable:
            phase = .unconfirmed
            failure = localized("We couldn’t open this page. Try again, or open it on the website.")
        case .ready: throw BasstokTransportError.invalidResponse
        }
    }

    mutating func receiveBrowserAccessPage(_ page: WebsiteReaderPage) throws {
        if page.state == .ready {
            guard [.forumIndex, .category, .forum, .recentActivity].contains(page.kind) else { throw BasstokTransportError.invalidResponse }
            phase = .complete; failure = nil
        } else { try receiveBrowserPage(page) }
    }

    var browserFeedback: String {
        switch phase {
        case .unsupported:
            localized("Sign-in has not been checked on a supported page. Keep this window open, open a post or private message, then tap Done again.")
        case .website:
            localized("The website requires a security check or does not allow Basstok’s server to read this page. Basstok cannot bypass this check.")
        default:
            failure ?? localized("Sign-in could not be verified. Open a post on the website and try Done again, or cancel.")
        }
    }
}


// Connection and reconnection share one transient form and the existing
// session/generation-qualified website operations. No credentials enter discovery.
@MainActor enum WebsiteSignInEntry {
    case connection(WebsiteReaderContext, address: String)
    case website(WebsiteLoginAttempt)

    var context: WebsiteReaderContext {
        switch self { case .connection(let context, _): context; case .website(let attempt): attempt.context }
    }
    var attempt: WebsiteLoginAttempt? {
        if case .website(let attempt) = self { attempt } else { nil }
    }
    var address: String {
        switch self { case .connection(_, let address): address; case .website(let attempt): attempt.baseURL }
    }
}

struct WebsiteNativeSignInView: View {
    static let consentMessage = "Basstok’s server uses your password and verification code to sign in without saving them. It saves your website session, registers for website updates, and checks watched posts and private conversation lists in the background to send notifications. The session may allow other actions. Disconnect to remove access."
    static let deviceConsentMessage = "Basstok sends pages you open in this browser to its server to display them privately for you. Passwords and cookies stay on this device. This does not verify your website identity or enable messages, posting, following or background updates. Disconnect to remove the website."
    static let browserConsentMessage = "Basstok sends this website’s browser cookies to its server to check and read this address. If you sign in, the session may allow account actions. Disconnect to remove access. Completing a browser check may not allow server access."
    private enum Field { case address, username, password, code }
    @Environment(AppState.self) private var state
    let entry: WebsiteSignInEntry
    var startWithBrowser = false
    let cancelled: () -> Void
    let selectedDiscussion: (LinkedWebsite, String) -> Void
    var deviceFinished: ((LinkedWebsite, WebsiteBrowserSession) -> Void)? = nil
    let finished: (LinkedWebsite, WebsiteReaderPage) -> Void
    @State private var selected: LinkedWebsite?
    @State private var installation: WebsiteInstallation?
    @State private var address = ""
    @State private var model = WebsiteNativeSignInState()
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var busy = false
    @State private var progress = "Checking website"
    @State private var completed = false
    @State private var operation: Task<Void, Never>?
    @State private var browser: WebsiteLoginAttempt?
    @State private var consent = false
    @State private var useBrowser = false
    @State private var passwordConsentGranted = false
    @State private var showsSignIn = false
    @State private var additionalLogin = false
    @State private var discussionAddress = ""
    @State private var recoveryFailure: String?
    @FocusState private var focusedField: Field?

    private var link: LinkedWebsite? { selected ?? entry.attempt?.link }
    private var targetURL: String? { entry.attempt?.url ?? link?.base_url }
    private var permitted: Bool { entry.context.permitsPublication(in: state) }
    private var connecting: Bool { entry.attempt == nil && link == nil }
    private var websiteAddress: String { link?.base_url ?? installation?.base_url ?? address }
    private var requiresPasswordConsent: Bool {
        (startWithBrowser || entry.attempt == nil) && !passwordConsentGranted
    }
    private var showsPasswordFields: Bool {
        model.phase == .password && (connecting || !requiresPasswordConsent)
    }
    private var credentialsComplete: Bool { !username.isEmpty && !password.isEmpty }
    private var existingConnections: [LinkedWebsite] {
        guard let installation else { return [] }
        return state.connectedWebsites.filter { $0.base_url == installation.base_url && $0.hasVerifiedWebsiteIdentity }
    }
    private var deviceBrowserConnection: Bool { connecting && useBrowser && !additionalLogin }

    var body: some View {
        Form {
            Section {
                if connecting {
                    LabeledContent(localized("Website")) {
                        TextField("example.com", text: $address)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focusedField, equals: .address).submitLabel(.next)
                            .onSubmit { primaryAction() }
                            .accessibilityIdentifier("linked-website-address")
                    }
                } else {
                    LabeledContent(localized("Website")) {
                        Text(verbatim: websiteAddress).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if showsPasswordFields {
                    if connecting && !additionalLogin {
                        DisclosureGroup(localized("Sign in"), isExpanded: $showsSignIn) {
                            credentialFields
                        }
                    } else {
                        credentialFields
                    }
                } else if !username.isEmpty {
                    LabeledContent(localized("Username")) { Text(verbatim: username).privacySensitive() }
                }
            } footer: {
                if connecting && !additionalLogin {
                    Text(localized("Read public posts, or sign in with your website account."))
                } else if showsPasswordFields {
                    Text(localized("Your password is used only to sign in and is not saved."))
                }
            }
            .disabled(busy)

            if connecting, installation?.state == .ready, !existingConnections.isEmpty {
                Section {
                    ForEach(existingConnections) { existing in
                        Text(verbatim: existing.signedInLabel).foregroundStyle(.secondary)
                    }
                    if !additionalLogin {
                        Button(localized("Sign in with another account")) {
                            additionalLogin = true; showsSignIn = true
                            username = ""; password = ""; focusedField = .username
                        }.accessibilityIdentifier("website-additional-login")
                    }
                }.disabled(busy)
            }

            if connecting, let installation {
                Section {
                    LabeledContent(localized("Connect to")) {
                        Text(verbatim: installation.base_url).textSelection(.enabled)
                            .accessibilityIdentifier("website-discovered-address")
                    }
                } footer: {
                    Text(localized(installation.state == .needsInteraction
                        ? "Complete this website’s check in the browser, then share its pages with Basstok to read on this device."
                        : "Check this address before connecting. Your website controls what you can read and post."))
                }
            }
            if model.phase == .verification {
                Section {
                    LabeledContent(localized("Code")) {
                        TextField(localized("Required"), text: $code)
                            .accessibilityLabel(localized("Authenticator code"))
                            .textContentType(.oneTimeCode).keyboardType(.numberPad).focused($focusedField, equals: .code)
                            .privacySensitive().accessibilityIdentifier("website-sign-in-code")
                    }
                    if let failure = model.failure { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("website-sign-in-failure") }
                } header: {
                    Text(localized("Verification code"))
                } footer: {
                    Text(localized("Enter the code from your existing authenticator for this website."))
                }
                .disabled(busy)
            } else if model.phase == .expired || model.phase == .unconfirmed {
                Section {
                    Text(localized(model.phase == .expired ? "This sign-in has expired." : "Website sign-in could not be verified."))
                    if let failure = model.failure { Text(failure).foregroundStyle(.secondary) }
                    Button(localized("Start again")) { run { await restart() } }.disabled(busy)
                }
            } else if model.phase == .unsupported || model.phase == .website {
                Section {
                    Text(localized(model.phase == .unsupported
                        ? "This page can’t confirm sign-in. Open a post or private message on the website, or paste its full link below."
                        : "This website needs a security check or another sign-in method. Some websites don’t allow access from Basstok."))
                }
            } else if let failure = model.failure {
                Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("website-sign-in-failure") }
            }
            if busy { Section { ProgressView(localized(progress)) }.accessibilityIdentifier("website-connection-progress") }
            if let recoveryFailure { Section { Text(recoveryFailure).foregroundStyle(.secondary).accessibilityIdentifier("website-connection-error") } }
            if model.phase == .unsupported || model.phase == .unconfirmed {
                Section {
                    LabeledContent(localized("Post or message link")) {
                        TextField(localized("Post or message link"), text: $discussionAddress)
                            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("website-sign-in-discussion-address")
                    }
                    Button(localized("Open link")) { run { await openDiscussion() } }
                        .disabled(busy || discussionAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("website-sign-in-discussion-open")
                } footer: {
                    Text(localized("Use a post or private-message link on this website. A new sign-in may still be needed."))
                }
            }
            if !connecting || installation != nil {
                Section {
                    Button(localized(model.phase == .unsupported ? "Choose post on website" : "Continue on website")) {
                        focusedField = nil
                        if connecting { useBrowser = true; consent = true }
                        else { run { await openBrowser() } }
                    }.disabled(busy).accessibilityIdentifier("website-sign-in-continue")
                    if !connecting, requiresPasswordConsent {
                        Button(localized("Use username and password")) { useBrowser = false; consent = true }.disabled(busy)
                    }
                }
            }
        }
        .disabled(!permitted)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(localized(entry.attempt == nil && !additionalLogin ? "Connect website" : "Sign in"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel")) { cancelSignIn() }
                    .accessibilityIdentifier(entry.attempt == nil ? "linked-website-entry-done" : "website-sign-in-cancel")
            }
            if connecting || showsPasswordFields {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized(connecting && !additionalLogin ? (installation == nil ? "Next" : "Connect") : "Sign in")) { primaryAction() }
                        .disabled(!permitted || busy || (connecting
                            ? address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (installation != nil && (showsSignIn || additionalLogin) && !credentialsComplete)
                            : !credentialsComplete))
                        .accessibilityIdentifier(connecting ? (installation == nil ? "linked-website-open" : "website-connect-confirm") : "website-sign-in-submit")
                }
            } else if model.phase == .verification {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Verify")) { run { await submit() } }
                        .disabled(!permitted || busy || code.isEmpty || code.count > 16 || !code.utf8.allSatisfy { (48...57).contains($0) })
                        .accessibilityIdentifier("website-sign-in-verify")
                }
            }
        }
        .sheet(item: $browser, onDismiss: {
            if entry.attempt?.link?.read_mode == .deviceDocument, !completed { cancelled() }
        }) { browserAttempt in
            WebsiteLoginView(attempt: browserAttempt) { target, cookies in
                await completeBrowser(browserAttempt, url: target, cookies: cookies)
            }
        }
        .onAppear { if address.isEmpty { address = entry.address } }
        .onChange(of: address) {
            installation = nil; recoveryFailure = nil; passwordConsentGranted = false; additionalLogin = false
            username = ""; password = ""; code = ""
            if connecting { model = WebsiteNativeSignInState() }
        }
        .onChange(of: showsSignIn) {
            if !showsSignIn && !additionalLogin { username = ""; password = ""; code = ""; focusedField = nil }
        }
        .onChange(of: model.phase) { focusedField = model.phase == .verification ? .code : nil }
        .task { if startWithBrowser, permitted { browser = entry.attempt } }
        .confirmationDialog(localized(deviceBrowserConnection ? "Share website pages with Basstok?" : "Allow server access to this website?"), isPresented: $consent, titleVisibility: .visible) {
            Button(localized(deviceBrowserConnection ? "Continue on website" : "Continue to sign-in")) {
                if connecting {
                    if deviceBrowserConnection {
                        password = ""; username = ""; code = ""
                        if let installation { browser = WebsiteLoginAttempt(installation: installation, context: entry.context) }
                    } else {
                        passwordConsentGranted = true
                        run { await connect(signIn: true) }
                    }
                }
                else { passwordConsentGranted = true; run { await restart() } }
            }
        } message: {
            Text(websiteAddress + "\n\n" + localized(deviceBrowserConnection
                ? Self.deviceConsentMessage
                : useBrowser ? "Basstok saves your website session, registers for website updates, and checks watched posts and private conversation lists in the background to send notifications. The session may allow other actions. Disconnect to remove access."
                : Self.consentMessage))
        }
        .onChange(of: state.presentationPublicationFence()) { invalidate() }
        .onChange(of: state.personalPresentationScope) { invalidate() }
        .onDisappear { invalidate() }
    }

    @ViewBuilder private var credentialFields: some View {
        LabeledContent(localized("Username")) {
            TextField(localized("Required"), text: $username)
                .accessibilityLabel(localized("Username or email"))
                .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focusedField, equals: .username).submitLabel(.next)
                .onSubmit { focusedField = .password }
                .privacySensitive().accessibilityIdentifier("website-sign-in-username")
        }
        LabeledContent(localized("Password")) {
            SecureField(localized("Required"), text: $password)
                .accessibilityLabel(localized("Password"))
                .textContentType(.password).focused($focusedField, equals: .password).submitLabel(.go)
                .onSubmit { primaryAction() }
                .privacySensitive().accessibilityIdentifier("website-sign-in-password")
        }
    }

    private func primaryAction() {
        guard permitted, !busy else { return }
        focusedField = nil
        if connecting {
            if installation == nil { run { await discover() } }
            else if installation?.state == .needsInteraction { useBrowser = true; consent = true }
            else if showsSignIn && credentialsComplete { useBrowser = false; consent = true }
            else if !showsSignIn { run { await connect(signIn: false) } }
        } else if showsPasswordFields && credentialsComplete { run { await submit() } }
    }

    @MainActor private func discover() async {
        guard permitted, !busy, connecting else { return }
        busy = true; progress = "Checking website"; recoveryFailure = nil; passwordConsentGranted = false
        defer { busy = false }
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let parts = URLComponents(string: value.contains("://") ? value : "https://" + value),
                  parts.scheme == "https", parts.host != nil, parts.user == nil, parts.password == nil,
                  parts.fragment == nil, parts.query == nil, let url = parts.url else { throw BasstokTransportError.invalidResponse }
            let candidate = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.discoverWebsite(baseURL: url.absoluteString)
            }
            guard !Task.isCancelled, permitted, address.trimmingCharacters(in: .whitespacesAndNewlines) == value else { return }
            guard let final = URLComponents(string: candidate.base_url), final.scheme == "https", final.host != nil,
                  final.user == nil, final.password == nil, final.query == nil, final.fragment == nil else { throw BasstokTransportError.invalidResponse }
            // Discovery may find another installation/origin. Do not carry typed
            // credentials to that destination; require fresh entry after disclosure.
            if final.host != parts.host || (final.port ?? 443) != (parts.port ?? 443) || (final.percentEncodedPath.isEmpty ? "/" : final.percentEncodedPath) != (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath) {
                password = ""; username = ""
                recoveryFailure = localized("This website uses a different address. Check it before continuing.")
            }
            installation = candidate
            if candidate.state == .needsInteraction {
                password = ""; username = ""; code = ""; showsSignIn = false
                try model.receive(.init(state: "needs_interaction", page: nil))
            }
        } catch {
            guard !Task.isCancelled, permitted else { return }
            if let error = error as? BasstokAPIError, (400..<500).contains(error.status) {
                recoveryFailure = error.errorDescription
            } else {
                recoveryFailure = localized("This website could not be reached. Check its address and try again.")
            }
        }
    }

    @MainActor private func connect(signIn: Bool) async {
        guard permitted, !busy, connecting, !additionalLogin || signIn, let installation else { return }
        busy = true; progress = "Connecting website"; recoveryFailure = nil
        do {
            let added = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.addLinkedWebsite(baseURL: installation.base_url, name: installation.name,
                    intent: additionalLogin ? .additionalLogin : .connect)
            }
            guard !Task.isCancelled, permitted else { busy = false; return }
            guard added.base_url == installation.base_url else { throw BasstokTransportError.invalidResponse }
            selected = added
            if !signIn {
                password = ""; username = ""; completed = true; busy = false
                selectedDiscussion(added, added.base_url)
                return
            }
            let current = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.beginWebsiteAuthorization(added.id)
            }
            guard !Task.isCancelled, permitted else { busy = false; return }
            guard current.id == added.id, current.base_url == added.base_url else { throw BasstokTransportError.invalidResponse }
            selected = current; busy = false
            if useBrowser {
                password = ""; code = ""
                browser = WebsiteLoginAttempt(link: current, url: current.base_url, context: entry.context)
            } else { await submit() }
        } catch {
            busy = false; password = ""; code = ""
            guard !Task.isCancelled, permitted else { return }
            if selected != nil { model.uncertain() }
            else {
                self.installation = nil
                recoveryFailure = localized("The website could not be added. Check its address again.")
            }
        }
    }

    @MainActor private func submit() async {
        guard permitted, !busy, !requiresPasswordConsent, let current = link, let targetURL else { return }
        let input = WebsiteNativeSignInInput(generation: current.generation, url: targetURL,
            username: model.phase == .password ? username : "", password: password, code: code)
        password = ""; code = ""; focusedField = nil
        busy = true; progress = "Signing in"
        defer { busy = false }
        do {
            let response = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.signInWebsite(current, input: input)
            }
            guard !Task.isCancelled, permitted, link == current else { return }
            try model.receive(response)
            if let page = response.page { try await complete(current, page: page) }
        } catch {
            guard !Task.isCancelled, permitted, link == current else { return }
            model.uncertain()
        }
    }

    @MainActor private func complete(_ current: LinkedWebsite, page: WebsiteReaderPage) async throws {
        guard page.state == .ready, websiteReaderAddress(page.url, baseURL: current.base_url) == page.url else {
            throw BasstokTransportError.invalidResponse
        }
        let values = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
            try await api.linkedWebsites()
        }
        guard !Task.isCancelled, permitted, link == current else { throw CancellationError() }
        guard let saved = values.first(where: { $0.id == current.id }), saved == current,
              saved.base_url == current.base_url, saved.hasSavedWebsiteSession,
              saved.source_name == page.verifiedSourceName else { throw BasstokTransportError.invalidResponse }
        selected = saved; completed = true
        if saved.consent_version != "website-server-browser-access-1" { registerNotifications(saved) }
        finished(saved, page)
    }

    @MainActor private func restart() async {
        guard permitted, !busy, let previous = link else { return }
        busy = true; progress = "Checking website"
        defer { busy = false }
        do {
            let current = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.beginWebsiteAuthorization(previous.id)
            }
            guard !Task.isCancelled, permitted, link == previous else { return }
            guard current.id == previous.id, current.base_url == previous.base_url else { throw BasstokTransportError.invalidResponse }
            selected = current; model = WebsiteNativeSignInState()
            password = ""; code = ""; recoveryFailure = nil
        } catch {
            guard !Task.isCancelled, permitted else { return }
            model.uncertain()
        }
    }

    @MainActor private func openBrowser() async {
        await restart()
        guard !Task.isCancelled, permitted, model.phase == .password, let selected, let targetURL else { return }
        browser = WebsiteLoginAttempt(link: selected, url: targetURL, context: entry.context,
            consent: entry.attempt?.browserConsent ?? .signedInSession)
    }

    @MainActor private func openDiscussion() async {
        guard permitted, !busy, let current = link else { return }
        guard let target = websiteReaderAddress(discussionAddress, baseURL: current.base_url) else {
            recoveryFailure = localized("Use a full HTTPS post or private-message link on this same website.")
            return
        }
        password = ""; code = ""; username = ""; focusedField = nil; recoveryFailure = nil
        busy = true
        defer { busy = false }
        do {
            try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.cancelWebsiteAuthorization(current)
            }
            guard !Task.isCancelled, permitted, link == current else { return }
            completed = true
            selectedDiscussion(current, target)
        } catch {
            guard !Task.isCancelled, permitted, link == current else { return }
            recoveryFailure = localized("Couldn’t open this post. Try again, or continue on the website.")
        }
    }

    @MainActor private func completeBrowser(_ browserAttempt: WebsiteLoginAttempt, url: String, cookies: [WebsiteSessionCookie]) async -> WebsiteBrowserVerification {
        if case .installation(let candidate) = browserAttempt.target {
            guard permitted, !busy, connecting, installation?.base_url == candidate.base_url,
                  websiteReaderAddress(url, baseURL: candidate.base_url) == url else {
                return .unconfirmed(localized("Website access changed. Cancel and start again."))
            }
            busy = true
            defer { busy = false }
            do {
                let document = try await browserAttempt.browser.document(url: candidate.base_url, baseURL: candidate.base_url)
                guard !Task.isCancelled, permitted else { throw CancellationError() }
                let added = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                    try await api.addLinkedWebsite(baseURL: candidate.base_url, name: candidate.name, deviceDocument: document)
                }
                guard !Task.isCancelled, permitted, connecting, installation?.base_url == candidate.base_url,
                      added.base_url == candidate.base_url, added.consent_version == "website-device-document-1",
                      added.read_mode == .deviceDocument, added.source_name == nil, let deviceFinished else { return .unconfirmed(localized("Website access changed. Cancel and start again.")) }
                selected = added; completed = true
                deviceFinished(added, browserAttempt.browser)
                return .verified
            } catch {
                guard !Task.isCancelled, permitted else { return .unconfirmed(localized("Website connection was cancelled.")) }
                return .unconfirmed((error as? BasstokAPIError)?.errorDescription ??
                    localized("This page could not be read. Complete the website’s check and open its forum home page, then try Done again."))
            }
        }
        guard let browserLink = browserAttempt.link else { return .unconfirmed(localized("Website access changed.")) }
        guard permitted, !busy, link == browserLink,
              websiteReaderAddress(url, baseURL: browserLink.base_url) == url else {
            return .unconfirmed(localized("Website access changed. Cancel and start sign-in again."))
        }
        busy = true
        defer { busy = false }
        do {
            if browserLink.read_mode == .deviceDocument {
                guard let deviceFinished else { throw BasstokTransportError.invalidResponse }
                let document = try await browserAttempt.browser.document(url: url, baseURL: browserLink.base_url)
                let page = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                    try await api.readLinkedWebsite(browserLink, url: url, deviceDocument: document)
                }
                guard !Task.isCancelled, permitted, link == browserLink else { throw CancellationError() }
                guard page.state == .ready, page.read_mode == .deviceDocument else {
                    return .unconfirmed(localized("Complete the website’s check and open a forum or post, then tap Done."))
                }
                completed = true; deviceFinished(browserLink, browserAttempt.browser)
                return .verified
            }
            let page = try await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                try await api.completeWebsiteAuthorization(browserLink,
                    url: browserAttempt.browserConsent == .browserAccess ? browserLink.base_url : url,
                    cookies: cookies, consent: browserAttempt.browserConsent)
            }
            guard !Task.isCancelled, permitted, link == browserLink else {
                return .unconfirmed(localized("Website access changed. Cancel and start sign-in again."))
            }
            if browserAttempt.browserConsent == .browserAccess { try model.receiveBrowserAccessPage(page) }
            else { try model.receiveBrowserPage(page) }
            if model.phase == .complete { try await complete(browserLink, page: page); return .verified }
        } catch {
            guard !Task.isCancelled, permitted else { return .unconfirmed(localized("Website sign-in was cancelled.")) }
            model.uncertain()
        }
        return model.phase == .unsupported ? .discussionRequired(model.browserFeedback) : .unconfirmed(model.browserFeedback)
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        operation?.cancel()
        operation = Task { await action() }
    }

    @MainActor private func registerNotifications(_ selected: LinkedWebsite) {
        let admitted = entry.context
        Task {
            _ = try? await state.withWebsiteReaderSession(admittedUnder: admitted) { api in
                try await api.registerWebsitePush(selected)
            }
        }
    }

    private func cancelSignIn() {
        operation?.cancel()
        password = ""; code = ""; username = ""; focusedField = nil
        completed = true
        guard let current = link, current.read_mode == .server else { cancelled(); return }
        busy = true
        operation = Task {
            try? await state.withWebsiteReaderSession(admittedUnder: entry.context) { api in
                if additionalLogin { try await api.removeLinkedWebsite(current.id) }
                else { try await api.cancelWebsiteAuthorization(current) }
            }
            guard !Task.isCancelled, permitted, link == current else { return }
            cancelled()
        }
    }

    private func invalidate() {
        operation?.cancel(); operation = nil
        password = ""; code = ""; username = ""; browser = nil
        guard !completed, permitted, let current = link, current.read_mode == .server else { return }
        completed = true
        let context = entry.context
        let removesPendingLogin = additionalLogin
        Task {
            try? await state.withWebsiteReaderSession(admittedUnder: context) { api in
                if removesPendingLogin { try await api.removeLinkedWebsite(current.id) }
                else { try await api.cancelWebsiteAuthorization(current) }
            }
        }
    }
}
