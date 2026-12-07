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
