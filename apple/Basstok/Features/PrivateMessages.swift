import SwiftUI

struct PrivateMessagesDestination: Identifiable, Hashable {
    enum Source: Equatable, Sendable {
        case contact(PersonalContactTarget, MemberIdentity)
        case inbox(PrivateMessagingInboxRow)
    }

    let id = UUID()
    let source: Source
    let title: String

    static func == (left: Self, right: Self) -> Bool { left.id == right.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct PrivateMessagesCredentialRecovery: View {
    let ids: [String]
    let busy: Bool
    let recover: (String?) -> Void
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localized("Messages setup could not be confirmed."))
                .font(.footnote).foregroundStyle(.secondary)
            if ids.isEmpty {
                Button(localized("Try again")) { recover(nil) }
            } else {
                Menu(localized("Review new chat app passwords")) {
                    ForEach(ids, id: \.self) { id in
                        Button(String(id.prefix(12))) { selection = id }
                    }
                }
            }
        }
        .disabled(busy)
        .confirmationDialog(localized("Revoke this chat app password?"), isPresented: Binding(
            get: { selection != nil }, set: { if !$0 { selection = nil } }
        ), titleVisibility: .visible, presenting: selection) { id in
            Button(localized("Revoke password"), role: .destructive) {
                selection = nil
                if ids.contains(id) { recover(id) }
            }
            Button(localized("Cancel"), role: .cancel) { selection = nil }
        } message: { id in
            Text(verbatim: localized("A chat app using password {0} will be signed out.", String(id.prefix(12))))
        }
    }
}

struct PrivateMessagesHistoryDestination: Identifiable {
    let id = UUID()
    let scope: PersonalPresentation.Scope
    let fence: AppState.PresentationPublicationFence

    @MainActor func permits(_ state: AppState) -> Bool {
        state.isAuthenticated && !state.isCommunityContext && state.selectedTab == .messages &&
            !state.accountPresentationUnavailable && !state.phoneVerificationRequired &&
            scope.matchesAccountRead(state.personalPresentationScope) && state.canPublishPresentation(fence)
    }
}

struct PrivateMessagesBackupConsent: ViewModifier {
    @Binding var isPresented: Bool
    let selection: PrivateMessagingRecovery.Head?
    let deferred: Bool
    let choose: (PrivateMessagingRecovery.Head, Bool) -> Void

    func body(content: Content) -> some View {
        content.alert(localized("Back up Messages automatically?"), isPresented: $isPresented,
            presenting: selection) { selection in
            Button(localized("Turn on")) { choose(selection, true) }
            if deferred {
                Button(localized("Not now"), role: .cancel) { choose(selection, false) }
            } else {
                Button(localized("Cancel"), role: .cancel) {}
            }
        } message: { _ in
            Text(localized("Back up text you’ve already opened or sent. To sync your recovery code between Apple devices, enable Passwords & Keychain in iCloud Settings."))
        }
    }
}


struct PrivateMessagesHistorySettings: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let destination: PrivateMessagesHistoryDestination
    @State private var status: PrivateMessagingRecovery.Status?
    @State private var task: Task<Void, Never>?
    @State private var requestID = UUID()
    @State private var failed = false
    @State private var notice: Notice?
    @State private var enableSelection: PrivateMessagingRecovery.Head?
    @State private var showsBackupConsent = false
    @State private var review: MaintenanceReview?
    @State private var codeSheet: CodeSheet?

    private enum Notice {
        case nothingToBackUp, backedUp, restored, savedKey, cleared, discarded, invalidKey

        var text: String {
            switch self {
            case .nothingToBackUp: localized("No opened or sent text to back up yet.")
            case .backedUp: localized("Messages history is backed up.")
            case .restored: localized("Messages history was restored.")
            case .savedKey: localized("The recovery code was saved in Keychain on this device.")
            case .cleared: localized("Messages backup was cleared.")
            case .discarded: localized("The unfinished backup was discarded.")
            case .invalidKey: localized("The recovery code could not unlock this backup.")
            }
        }

        var identifier: String {
            switch self {
            case .restored: "messages-history-restored"
            case .cleared: "messages-history-cleared"
            default: "messages-history-status"
            }
        }
    }

    private enum CodeSheet: Identifiable {
        case display(String), entry

        var id: Bool {
            if case .entry = self { return true }
            return false
        }

        var value: String? {
            if case let .display(code) = self { return code }
            return nil
        }
    }

    private struct MaintenanceReview: Identifiable {
        let id = UUID()
        let action: PrivateMessagingRecovery.Maintenance
        let selection: PrivateMessagingRecovery.Head

        var label: String {
            action == .clear ? localized("Clear Messages backup") : localized("Discard unfinished backup")
        }

        var explanation: String {
            action == .clear ?
                localized("The saved backup will be deleted. You can still read messages already on this device.") :
                localized("Only the unfinished backup will be removed.")
        }

        var identifier: String {
            action == .clear ? "messages-history-confirm-clear" : "messages-history-confirm-discard"
        }
    }

    private var admitted: Bool { destination.permits(state) }

    var body: some View {
        NavigationStack {
            Form {
                if admitted {
                    if let status { controls(status) }
                    if task != nil {
                        ProgressView(localized(status?.selection.retirementPending == true ?
                            "Clearing Messages backup…" : "Checking Messages history…"))
                    }
                    if let notice {
                        Text(notice.text).foregroundStyle(.secondary)
                            .accessibilityIdentifier(notice.identifier)
                    }
                    if failed {
                        Section {
                            Text(localized("Couldn’t confirm Messages history. Try again.")).foregroundStyle(.secondary)
                            Button(localized("Try again")) { refresh() }
                        }
                    }
                }
            }
            .disabled(!admitted || task != nil)
            .navigationTitle(localized("Messages history"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Close"), systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly).accessibilityIdentifier("messages-history-done")
                }
            }
            .refreshable { await refreshAndWait() }
        }
        .task { refresh() }
        .modifier(PrivateMessagesBackupConsent(isPresented: $showsBackupConsent, selection: enableSelection,
            deferred: false) { selection, enabled in
            if enabled { run(.enableAutomatic(selection)) }
            enableSelection = nil
        })
        .sheet(item: $codeSheet) { sheet in
            if admitted {
                PrivateMessagesRecoveryCode(displayed: sheet.value) { key in
                    codeSheet = nil
                    run(.restore(key))
                }
            }
        }
        .sheet(item: $review) { decision in
            if admitted {
                maintenanceReview(decision)
                    .presentationDetents([.medium, .large])
            }
        }
        .onChange(of: admitted) { _, current in if !current { retire(); dismiss() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { retire() }
            else if admitted { refresh() }
        }
        .onDisappear { retire(); status = nil; notice = nil }
    }

    @ViewBuilder private func controls(_ status: PrivateMessagingRecovery.Status) -> some View {
        let selection = status.selection
        let clearing = selection.retirementPending == true
        let pending = selection.pendingRequestID != nil
        Section {
            if status.automatic == true {
                Button(localized("Turn off on this device")) { run(.disableAutomatic) }
            } else if !clearing && !pending {
                Button(localized("Turn on backup")) { enableSelection = selection; showsBackupConsent = true }
                    .accessibilityIdentifier("messages-history-enable")
            }
            if !clearing && !status.mayDiscard {
                Button(localized("Back up now")) { run(.backup) }
            }
        } header: {
            Text(localized("Automatic backup"))
        } footer: {
            if selection.head == nil && !clearing {
                Text(localized("No Messages backup yet."))
            }
        }
        if selection.head != nil {
            Section {
                Button(localized("Use a recovery code")) { codeSheet = .entry }
                    .accessibilityIdentifier("messages-history-restore-code")
                Button(localized("Restore Messages history")) { run(.restore(nil)) }
                Button(localized("Show recovery code")) { run(.revealKey) }
                    .accessibilityIdentifier("messages-history-show-key")
                Button(localized("Save recovery code in Keychain")) { run(.saveWithKeychain) }
            } footer: {
                Text(localized("Keep a recovery code to restore your backup if it doesn’t sync to your new device."))
            }
        }
        if clearing || status.mayDiscard || (selection.head != nil && !pending) {
            Section {
                if clearing {
                    Button(localized("Continue clearing backup")) { run(.maintenance(.retire, selection)) }
                } else if status.mayDiscard {
                    Button(localized("Discard unfinished backup"), role: .destructive) {
                        review = .init(action: .discard, selection: selection)
                    }
                } else {
                    Button(localized("Clear Messages backup"), role: .destructive) {
                        review = .init(action: .clear, selection: selection)
                    }.accessibilityIdentifier("messages-history-clear")
                }
            }
        }
    }

    private func maintenanceReview(_ decision: MaintenanceReview) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(decision.explanation)
                }
                Section {
                    Button(role: .destructive) {
                        review = nil
                        run(.maintenance(decision.action, decision.selection))
                    } label: {
                        Text(decision.label).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    .accessibilityIdentifier(decision.identifier)
                }
            }
            .navigationTitle(decision.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Close"), systemImage: "xmark") { review = nil }
                        .labelStyle(.iconOnly).accessibilityIdentifier("messages-history-cancel-review")
                }
            }
        }
    }

    private func retire() {
        requestID = UUID()
        task?.cancel()
        task = nil
        codeSheet = nil
        review = nil
        enableSelection = nil
        showsBackupConsent = false
    }

    private func refresh() { run(nil) }

    private func refreshAndWait() async {
        refresh()
        await task?.value
    }

    private func run(_ request: PrivateMessagingRecovery.Request?) {
        guard admitted, scenePhase == .active, task == nil else { return }
        let id = UUID()
        requestID = id
        failed = false
        notice = nil
        task = Task {
            defer { if requestID == id { task = nil } }
            do {
                if let request {
                    var result = try await perform(request, id: id)
                    while case .progress(.more) = result {
                        try await Task.sleep(for: .seconds(1))
                        guard current(id) else { return }
                        result = try await perform(request, id: id)
                    }
                    guard current(id) else { return }
                    show(result, for: request)
                    if case .revealKey = request { return }
                }
                let latest = try await state.privateMessagingRecoveryStatus()
                guard current(id) else { return }
                status = latest
                failed = latest == nil
            } catch PrivateMessagingRecovery.Failure.invalidKey {
                guard current(id) else { return }
                if case .some(.restore) = request { notice = .invalidKey }
                else { failed = true }
            } catch {
                guard current(id) else { return }
                failed = true
                status = nil
            }
        }
    }

    private func current(_ id: UUID) -> Bool {
        requestID == id && admitted && scenePhase == .active && !Task.isCancelled
    }

    private func perform(_ request: PrivateMessagingRecovery.Request, id: UUID) async throws -> PrivateMessagingRecovery.Result {
        try await state.performPrivateMessagingRecovery(request) { head in
            guard current(id), let status else { return }
            self.status = .init(selection: head, automatic: false, mayDiscard: status.mayDiscard)
        }
    }

    private func show(_ result: PrivateMessagingRecovery.Result, for request: PrivateMessagingRecovery.Request) {
        switch (request, result) {
        case (.backup, .progress(.empty)): notice = .nothingToBackUp
        case (.backup, .progress(.complete)): notice = .backedUp
        case (.restore, .progress(.complete)): notice = .restored
        case (.revealKey, .key(let value)): codeSheet = .display(value)
        case (.saveWithKeychain, .changed): notice = .savedKey
        case (.maintenance(.discard, _), .selected): notice = .discarded
        case (.maintenance, .selected(let head)) where head.head == nil && head.retirementPending != true: notice = .cleared
        default: break
        }
    }
}

private struct PrivateMessagesRecoveryCode: View {
    @Environment(\.dismiss) private var dismiss
    let displayed: String?
    let restored: (String) -> Void
    @State private var code = ""

    private var restoreCode: Binding<String> {
        .init(get: { code }, set: {
            let candidate = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            code = candidate.utf8.count <= 44 ? candidate : ""
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                if let displayed {
                    Section {
                        Text(verbatim: displayed).font(.body.monospaced())
                            .textSelection(.enabled).privacySensitive()
                            .accessibilityIdentifier("messages-history-recovery-code")
                    } footer: { Text(localized("Keep this code somewhere only you can access.")) }
                } else {
                    Section {
                        SecureField(localized("Recovery code"), text: restoreCode)
                            .keyboardType(.asciiCapable).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().privacySensitive()
                            .accessibilityIdentifier("messages-history-restore-field")
                    } footer: { Text(localized("Enter the recovery code for this backup.")) }
                    Button(localized("Restore Messages history")) {
                        let key = code
                        code = ""
                        restored(key)
                    }.disabled(PrivateMessagingEnvelope.base64(code, count: 32...32) == nil)
                        .accessibilityIdentifier("messages-history-restore-apply")
                }
            }
            .navigationTitle(localized("Recovery code"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Close"), systemImage: "xmark") {
                        code = ""
                        dismiss()
                    }.labelStyle(.iconOnly).accessibilityIdentifier("messages-history-key-done")
                }
            }
        }
        .onDisappear { code = "" }
    }
}


struct PrivateMessagesDetail: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Binding private var text: String
    private let destination: PrivateMessagesDestination
    private let tabBar: Visibility
    @State private var scope: PersonalPresentation.Scope?
    @State private var session: PrivateMessagingSession?
    @State private var operation: Task<Void, Never>?
    @State private var opening: PrivateMessagingSession.Opening?
    @State private var lines: [PrivateMessagingSession.Line] = []
    @State private var before: String?
    @State private var focused = false
    @State private var comparing = false
    @State private var comparison = ""
    @State private var fingerprints: PrivateMessagingSession.Fingerprints?
    @State private var issue: String?
    @State private var pending = false
    @State private var newer = false
    @State private var discardedNewer = false
    @State private var busy = false
    @State private var credentialReview: [String]?
    @State private var lastMessage: String?

    init(destination: PrivateMessagesDestination, text: Binding<String>, tabBar: Visibility = .hidden) {
        self.destination = destination
        _text = text
        self.tabBar = tabBar
    }

    init(row: PrivateMessagingInboxRow, text: Binding<String>, tabBar: Visibility = .hidden) {
        self.init(destination: .init(source: .inbox(row), title: row.peer.displayName ?? localized("Private message")),
                  text: text, tabBar: tabBar)
    }

    private var admitted: Bool {
        state.isAuthenticated && !state.isCommunityContext && state.selectedTab == .messages &&
            !state.accountPresentationUnavailable && !state.phoneVerificationRequired &&
            scope?.matchesAccountRead(state.personalPresentationScope) == true
    }

    private var page: PrivateMessagingSession.Page? {
        switch opening {
        case let .ready(page), let .waitingForPeer(page), let .changed(page, _), let .previousInstallation(page): page
        case nil: nil
        }
    }

    private var name: String { page?.attribution ?? destination.title }

    private var binding: String? {
        if case let .ready(page) = opening { return page.binding }
        return nil
    }

    private var canSend: Bool {
        admitted && scenePhase == .active && binding != nil && !busy && !pending &&
            (1...ChatEditingBuffers.maximumTextBytes).contains(text.utf8.count) &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var editingText: Binding<String> {
        Binding(get: { admitted ? text : "" }, set: { value in
            guard admitted, value.utf8.count <= ChatEditingBuffers.maximumTextBytes else { return }
            text = value
        })
    }

    var body: some View {
        Group {
            if admitted {
                ChatKeyboardViewport {
                    VStack(spacing: 0) {
                        transcript.frame(minHeight: 0, maxHeight: .infinity)
                        if binding != nil { composer.fixedSize(horizontal: false, vertical: true).layoutPriority(1) }
                    }
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .safeAreaInset(edge: .top, spacing: 0) { identityHeader }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(admitted ? name : localized("Messages"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: admitted ? .title : nil)
        .toolbar(tabBar, for: .tabBar)
        .toolbar {
            if admitted && session != nil {
                ToolbarItem(placement: .topBarTrailing) { details }
            }
        }
        .alert(localized("Verify encryption code"), isPresented: $comparing, presenting: fingerprints) { _ in
            TextField(localized("Their encryption code"), text: $comparison)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(localized("Verify")) {
                let candidate = comparison
                comparison = ""
                start { await verify(candidate) }
            }
            Button(localized("Cancel"), role: .cancel) { comparison = "" }
        } message: { codes in
            let yourCode = localized("Your encryption code\n{0}", codes.own)
            Text(verbatim: yourCode + "\n\n" + localized("Ask the other person for their code in a separate conversation."))
        }
        .task { await begin() }
        .onChange(of: state.personalPresentationScope) {
            if !admitted { retire() }
        }
        .onChange(of: state.selectedTab) { _, tab in
            if tab != .messages { retire() }
            else { start { await begin() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && admitted, session != nil { start { await load(.refresh) } }
        }
        .onDisappear { retire() }
    }

    private var identityHeader: some View {
        VStack(spacing: 0) {
            MemberAvatar(name: name, size: identitySize)
                .accessibilityHidden(true)
            identityName
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-identity-header")
    }

    private var identitySize: CGFloat {
        if #available(iOS 26.0, *) { 60 }
        return 48
    }

    @ViewBuilder private var identityName: some View {
        if #available(iOS 26.0, *), session != nil {
            detailsMenu { identityLabel }.font(.body.weight(.semibold)).buttonStyle(.glass).buttonBorderShape(.capsule)
        } else if session != nil {
            detailsMenu { identityLabel }.font(.caption).buttonStyle(.plain)
        } else {
            Text(verbatim: name).font(.headline).multilineTextAlignment(.center)
        }
    }

    private var identityLabel: some View {
        HStack(spacing: 4) {
            Text(verbatim: name).lineLimit(2).multilineTextAlignment(.center)
            Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }.foregroundStyle(.primary)
    }

    private var details: some View {
        detailsMenu { MoreActionsLabel(title: localized("Details")) }
            .accessibilityIdentifier("chat-details-menu")
    }

    private func detailsMenu<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Menu(content: {
            Button(localized("Verify encryption code"), systemImage: "lock") {
                focused = false
                start { await readFingerprints() }
            }.disabled(busy)
        }, label: label)
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 8) {
                    if let before {
                        Button(localized("Load earlier messages")) { start { await load(.earlier(before)) } }
                            .disabled(busy)
                    }
                    status
                    ForEach(lines) { line in
                        MessageBubbleRow(isOutgoing: line.mine) {
                            EmptyView()
                        } content: {
                            MessageBubbleBody(isOutgoing: line.mine) {
                                if let body = line.body { Text(verbatim: body).textSelection(.enabled) }
                                else { Text(localized("Encrypted message unavailable")).italic() }
                            }
                            .accessibilityHint(line.stamp.formatted(date: .abbreviated, time: .shortened))
                        }
                        .id(line.id)
                    }
                    if discardedNewer {
                        Button(localized("Show latest messages")) { start { await load(.open(retrySetup: false, revoking: nil)) } }
                            .disabled(busy)
                    } else if newer {
                        Button(localized("Load more messages")) { start { await load(.refresh) } }.disabled(busy)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load(.refresh) }
            .onChange(of: lastMessage) { _, id in if let id { scroll.scrollTo(id, anchor: .bottom) } }
        }
    }

    @ViewBuilder private var status: some View {
        if let page {
            SwiftUI.Label(localized("End-to-end encrypted"), systemImage: "lock")
                .font(.footnote).foregroundStyle(.secondary)
            switch opening {
            case .changed:
                Text(localized("Their device changed. Verify its encryption code to continue."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            case .waitingForPeer:
                Text(localized("This person’s Messages device is unavailable."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            case .previousInstallation:
                Text(localized("Messages is active on another device.")).font(.footnote).foregroundStyle(.secondary)
            default:
                Text(localized(trustLabel(page.trust))).font(.caption).foregroundStyle(.secondary)
            }
        }
        if let issue {
            Text(verbatim: issue).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        if busy && opening == nil {
            ProgressView().accessibilityLabel(localized("Loading messages"))
        }
        if let credentialReview {
            PrivateMessagesCredentialRecovery(ids: credentialReview, busy: busy) { id in
                start { await load(.open(retrySetup: true, revoking: id)) }
            }
        } else if !busy && (opening == nil || page?.trust == .firstUse || issue != nil) {
            Button(localized(opening == nil ? "Try again" : "Open encrypted messages")) {
                start { await load(.open(retrySetup: false, revoking: nil)) }
            }
            .accessibilityIdentifier("private-messages-open")
        }
    }

    private func trustLabel(_ trust: PrivateMessagingSession.Trust) -> String {
        switch trust {
        case .firstUse: "First use"
        case .remembered: "Device remembered"
        case .verified: "Device verified"
        }
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if pending {
                HStack {
                    Text(localized("Waiting to confirm your message")).font(.footnote)
                    Button(localized("Retry")) { _ = send(retry: true) }.disabled(busy)
                }
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                ChatTextInput(text: editingText, focused: $focused, editingContext: nil,
                    editable: admitted, fieldIdentifier: "private-messages-draft", send: { send() })
                    .padding(.horizontal, 12)
                Button { _ = send() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)).frame(width: 44, height: 44)
                }
                .accessibilityLabel(localized("Send message"))
                .accessibilityIdentifier("private-messages-send")
                .disabled(!canSend)
            }
            .padding(6)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 10).padding(.vertical, 8)
        }.background(.bar)
    }

    private enum Read: Sendable { case open(retrySetup: Bool, revoking: String?), refresh, earlier(String) }

    private func begin() async {
        if scope == nil { scope = state.personalPresentationScope }
        await load(.open(retrySetup: false, revoking: nil))
    }

    private func load(_ command: Read) async {
        guard admitted, scenePhase == .active, !busy else { return }
        busy = true
        credentialReview = nil
        defer { busy = false }
        do {
            if session == nil {
                let prepared: PrivateMessagingSession?
                switch destination.source {
                case let .contact(target, peer): prepared = try await state.preparePrivateMessaging(target, expected: peer)
                case let .inbox(row): prepared = try await state.preparePrivateMessaging(row)
                }
                guard admitted, !Task.isCancelled else { return }
                session = prepared
            }
            guard let session else { throw PrivateMessagingSession.Failure.unavailable }
            let value = try await state.usePrivateMessaging(session) { session in
                switch command {
                case let .open(retry, id): return try await session.open(retryCredentialSetup: retry, revoking: id)
                case .refresh: return try await session.refresh()
                case let .earlier(before): return try await session.loadEarlier(before: before)
                }
            }
            guard admitted, !Task.isCancelled else { return }
            apply(value, command: command)
        } catch { present(error) }
    }

    private func apply(_ value: PrivateMessagingSession.Opening, command: Read) {
        opening = value
        issue = nil
        guard let page else { return }
        pending = page.pending
        var combined: [String: PrivateMessagingSession.Line] = [:]
        let keepVisiblePage = !page.newest || (!discardedNewer && !lines.isEmpty &&
            !Set(lines.map(\.id)).isDisjoint(with: page.lines.map(\.id)))
        switch command {
        case .earlier: before = page.before
        case .open, .refresh:
            if page.newest, !keepVisiblePage { before = page.before }
            newer = page.forwardMore
        }
        if keepVisiblePage { combined = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0) }) }
        for line in page.lines where line.body != nil || combined[line.id]?.body == nil { combined[line.id] = line }
        let ordered = combined.values.sorted { ($0.stamp, $0.id) < ($1.stamp, $1.id) }
        if case .earlier = command, ordered.count > 64 {
            lines = Array(ordered.prefix(64))
            discardedNewer = true
        } else {
            lines = Array(ordered.suffix(64))
            if ordered.count > 64 { before = lines.first?.id }
            if page.newest { discardedNewer = false }
        }
        if case .earlier = command { return }
        lastMessage = lines.last?.id
    }

    @discardableResult private func send(retry: Bool = false) -> Bool {
        guard admitted, let session, let binding, !busy, (retry ? pending : canSend) else { return false }
        let draft = retry ? nil : text
        start {
            busy = true
            do {
                let confirmation = try await state.usePrivateMessaging(session) { try await $0.send(draft, displayedBinding: binding) }
                guard admitted, !Task.isCancelled else { busy = false; return }
                pending = confirmation.result != .accepted
                if let draft, confirmation.result != .previousPending, text == draft { text = "" }
                if let line = confirmation.line, !lines.contains(where: { $0.id == line.id }) {
                    if lines.count >= 64 {
                        lines.removeFirst()
                        before = lines.first?.id
                    }
                    lines.append(line)
                    lastMessage = line.id
                }
                issue = nil
                busy = false
                if confirmation.result == .accepted { await load(.open(retrySetup: false, revoking: nil)) }
            } catch {
                busy = false
                present(error)
                if (error as? PrivateMessagingSession.Failure) == .differentDevice { await load(.refresh) }
            }
        }
        return true
    }

    private func readFingerprints() async {
        guard admitted, let session, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let codes = try await state.usePrivateMessaging(session) { try await $0.fingerprint() }
            guard admitted, !Task.isCancelled else { return }
            fingerprints = codes
            comparison = ""
            comparing = true
        } catch { present(error) }
    }

    private func verify(_ compared: String) async {
        guard admitted, let session, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value = try await state.usePrivateMessaging(session) { try await $0.verify(compared) }
            guard admitted, !Task.isCancelled else { return }
            apply(.ready(value), command: .open(retrySetup: false, revoking: nil))
        } catch { present(error) }
    }

    private func start(_ action: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        operation?.cancel()
        operation = Task { await action() }
    }

    private func present(_ error: Error) {
        guard admitted, !Task.isCancelled, !(error is CancellationError) else { return }
        switch error {
        case PrivateMessagingSession.Failure.verificationMismatch: issue = localized("The encryption codes don’t match.")
        case PrivateMessagingSession.Failure.earlierSubmission: issue = localized("Confirm your earlier message before continuing.")
        case PrivateMessagingSession.Failure.firstDeviceUnavailable: issue = localized("This person’s Messages device is unavailable.")
        case let PrivateMessagingSession.Failure.credentialUnconfirmed(ids):
            credentialReview = ids
            issue = nil
        default: issue = localized("Private messages are unavailable.")
        }
    }

    private func retire() {
        operation?.cancel()
        operation = nil
        focused = false
        comparing = false
        comparison = ""
        fingerprints = nil
        session = nil
        lines = []
        opening = nil
        issue = nil
        before = nil
        pending = false
        newer = false
        discardedNewer = false
        credentialReview = nil
        lastMessage = nil
        busy = false
    }
}
