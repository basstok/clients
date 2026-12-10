import SwiftUI

// A remembered read is useful presentation, never mutation authority. Unknown
// capability leaves the existing workspace to perform its own current read.
private func mailboxProviderStatus(_ entry: MailboxImportView.Entry, receiving: MailboxReceiving?) -> String? {
    let available: Bool?
    switch entry {
    case .google: available = receiving?.googleAvailable
    case .microsoft: available = receiving?.microsoftAvailable
    case .icloud, .yahoo, .proton, .other: return nil
    }
    if receiving?.connection != nil { return localized("Receiving account already connected") }
    return available == false ? localized("Sign-in unavailable") : nil
}

// Every catalogue provider shares
// the same icon column and text alignment, independent of its artwork.
struct AccountProviderRowLabel<Icon: View>: View {
    let title: String
    let detail: String?
    let icon: Icon

    init(_ title: String, detail: String? = nil, @ViewBuilder icon: () -> Icon) {
        self.title = title
        self.detail = detail
        self.icon = icon()
    }

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 36, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).foregroundStyle(.primary)
                if let detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary) }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MailboxAccountProviderLabel: View {
    let entry: MailboxImportView.Entry
    var status: String?
    private var title: String {
        switch entry {
        case .google: "Google"
        case .microsoft: "Microsoft"
        case .yahoo: "Yahoo Mail"
        case .icloud: "iCloud"
        case .proton: "Proton Mail"
        case .other: localized("Other Mail Account")
        }
    }
    var body: some View {
        AccountProviderRowLabel(title, detail: status) {
            switch entry {
            case .google: Image("EmailProviderGoogle").renderingMode(.original).resizable().scaledToFit()
            case .microsoft: Image("EmailProviderMicrosoft").renderingMode(.original).resizable().scaledToFit()
            case .yahoo: Image("EmailProviderYahoo").renderingMode(.original).resizable().scaledToFit()
            case .icloud: Image("EmailProviderICloud").renderingMode(.original).resizable().scaledToFit()
            case .proton: Image("EmailProviderProton").renderingMode(.original).resizable().scaledToFit()
            case .other: Image(systemName: "envelope").font(.title2).foregroundStyle(.tint)
            }
        }
    }
}


// Discovery names services only. The selected workspace reads current access
// and enforces the existing connection and provider-authorization limits.
struct MailboxAccountProviderRows: View {
    var body: some View {
        ForEach(MailboxImportView.Entry.allCases, id: \.self) { entry in
            NavigationLink(value: AccountNavigationDestination.settings(.mailboxProvider(entry))) {
                MailboxAccountProviderLabel(entry: entry)
            }
            .accessibilityIdentifier("email-account-provider-" + entry.rawValue)
        }
    }
}

@MainActor private func mailboxAccountInventory(_ state: AppState) -> MailboxPresentation.MailboxAccounts? {
    guard state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable,
          let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: state.personalPresentationScope),
          saved.mailbox.owner == state.currentMemberIdentity else { return nil }
    return saved
}

// One read path and the existing presentation slot serve Mailboxes and Account.
@MainActor private func refreshMailboxAccounts(_ state: AppState, scope: PersonalPresentation.Scope,
                                              current: () -> Bool) async -> Bool {
    var failed = false
    func retire(_ error: Error) -> Bool {
        guard (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true else { return false }
        state.personalPresentation.mailbox.discardMailboxAccounts(); return true
    }
    do {
        let target = try await state.personalPresentation.mailbox.loadMailbox()
        guard current(), target.owner == state.currentMemberIdentity else { return false }
        if !state.isCommunityContext {
            do {
                let value = try await state.managedEmail()
                guard current() else { return false }
                state.personalPresentation.mailbox.storeMailboxAccounts(mailbox: target, scope: scope, managed: value)
            } catch { guard current() else { return false }; if retire(error) { return true }; failed = true }
        }
        do {
            _ = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: target)
            guard current() else { return false }
        } catch { guard current() else { return false }; if retire(error) { return true }; failed = true }
        do {
            _ = try await state.personalPresentation.mailbox.mailboxSending(mailbox: target)
            guard current() else { return false }
        } catch { guard current() else { return false }; if retire(error) { return true }; failed = true }
    } catch { if current() { _ = retire(error); failed = true } }
    return failed
}

private struct MailboxAccountLabel: View {
    let account: MailboxEmailAccount
    @Environment(AppState.self) private var state
    var body: some View {
        let title = account.displayTitle(name: state.ownDisplayName, handle: state.member?.handle)
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
            if title != account.address {
                Text(verbatim: account.address).font(.subheadline).foregroundStyle(.secondary)
            } else {
                Text(account.serviceSummary).font(.subheadline).foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

private struct MailboxAccountDestination: View {
    let account: MailboxEmailAccount
    let mailbox: Mailbox
    var body: some View {
        switch account {
        case let .basstok(address):
            MailboxEmailAccountInspection(mailbox: mailbox, account: .basstok(address))
        case let .receiving(connection, sender):
            MailboxImportView(account: .receiving(connection.connectionID, sendingID: sender?.connectionID), embedded: true)
        case let .sending(sender):
            switch sender.method {
            case .basstok: MailboxEmailAccountInspection(mailbox: mailbox, account: .basstok(sender.address))
            case .smtp: MailboxImportView(account: .sending(sender.connectionID), embedded: true)
            case .google, .microsoft:
                MailboxEmailAccountInspection(mailbox: mailbox, account: .sending(sender.connectionID, address: sender.address))
            }
        }
    }
}

struct MailboxInboxView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        MailboxInboxWorkspace(state: state)
    }
}


// Announce confirmed empty mailboxes without hiding their destinations.
private struct MailboxListPresentation {
    var emptyFolders: Set<EmailFolder> = []
    var emptyStarred = false

    @MainActor mutating func update(from read: MailboxEmailRead, state: AppState) {
        guard read.canPresent(in: state) else { self = .init(); return }
        if state.personalPresentation.mailbox.pendingMailboxEmails.allSatisfy(\.isFinished) {
            let emptyInventory = read.hasEmptyInventory(in: state)
            for folder in EmailFolder.allCases where emptyInventory || read.hasEmptyRead(for: .init(folder: folder), in: state) {
                emptyFolders.insert(folder)
            }
            if emptyInventory || read.hasEmptyRead(for: .init(folder: nil, starred: true), in: state) { emptyStarred = true }
        }
        // New successful content replaces an old empty presentation, including
        // when the current read is a Search or another collection.
        for item in read.items {
            emptyFolders.remove(item.organization.folder)
            if item.organization.starred { emptyStarred = false }
        }

    }
}

private struct MailboxInboxWorkspace: View {
    private enum Destination: Hashable {
        case folder(EmailFolder), starred, label(String), email(MailboxReaderRoute), pending(PendingDestination)
        case account(AccountDestination)

        var isReader: Bool {
            switch self {
            case .email, .pending: true
            default: false
            }
        }
    }
    // The existing navigation path owns this presentation snapshot. Its identity
    // stays stable while the original pending-send owner updates delivery state.
    private struct PendingDestination: Hashable {
        let email: PendingMailboxEmail
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.email.id == rhs.email.id }
        func hash(into hasher: inout Hasher) { hasher.combine(email.id) }
    }
    private struct AccountDestination: Hashable {
        let mailbox: Mailbox
        let account: MailboxEmailAccount
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.mailbox.locator == rhs.mailbox.locator && lhs.account.id == rhs.account.id }
        func hash(into hasher: inout Hasher) { hasher.combine(mailbox.locator); hasher.combine(account.id) }
    }
    private struct AccountsReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let generation: UInt64
        let revision: UInt64
        let active: Bool
    }
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let active: Bool
        let query: MailboxEmailQuery
        let revision: UInt64
    }
    private struct NavigationIdentity: Equatable {
        let selected: Bool
        let revision: Int
    }
    private struct NewEmail: Identifiable {
        let id = UUID()
        var mailbox: Mailbox? = nil
    }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var windowSizeClass
    @State private var model: MailboxEmailRead
    @State private var path: [Destination]
    @State private var tabReturnRevision: Int?
    @State private var accountsBusy = false
    @State private var accountsFailed = false
    @State private var accountsRequestID = UUID()
    @State private var emailPhotoRefresh = UUID()
    @State private var search = ""
    @State private var searchPresented = false
    @State private var editMode = EditMode.inactive
    @State private var selection: Set<String> = []
    private struct MoveSelection: Identifiable {
        let id = UUID()
        let items: [MailboxSummary]
        let mailbox: MailboxLocator
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let accessRevision: UInt64
    }
    @State private var movingSelection: MoveSelection?
    @State private var composing: NewEmail?
    @State private var scheduled = false
    @State private var mailboxList: MailboxListPresentation
    @State private var changing = false
    @State private var mailboxSetupScope: PersonalPresentation.Scope?
    @State private var mailboxSetupFailed = false
    @State private var moved: [MailboxFolderMove] = []
    @State private var moveScope: PersonalPresentation.Scope?
    @State private var failed = false
    @State private var deletionUnconfirmed = false
    @State private var deletion: MailboxDeletionSelection?
    @State private var createsLabel = false
    @State private var labelName = ""
    @State private var labelRequestID = UUID().uuidString.lowercased()
    @State private var restored: PendingMailboxEmail?
    @State private var resumedDraft: MailboxEmailPresentation?
    @State private var draftOpening: EmailLocator?

    init(state: AppState) {
        let read = state.personalPresentation.mailbox.inbox
        let opensInbox = read.prefersInbox(in: state)
        _model = State(initialValue: read)
        _path = State(initialValue: opensInbox ? [.folder(.inbox)] : [])
        var presentation = MailboxListPresentation()
        presentation.update(from: read, state: state)
        _mailboxList = State(initialValue: presentation)
    }

    private var labels: [Label] { model.canPresent(in: state) ? model.labels : [] }

    private var folder: EmailFolder {
        if case .folder(let folder)? = path.first { return folder }
        return .inbox
    }
    private var starredOnly: Bool { path.first == .starred }
    private var labelID: String? {
        if case .label(let id)? = path.first { return id }
        return nil
    }

    private var query: MailboxEmailQuery {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(folder: text.isEmpty && !starredOnly && labelID == nil ? folder : nil,
            query: text, starred: starredOnly ? true : nil, labelID: labelID)
    }
    private var identity: ReadIdentity {
        .init(scope: state.personalPresentationScope,
            active: state.isAuthenticated && !state.phoneVerificationRequired && !state.accountPresentationUnavailable && state.selectedTab == .email,
            query: query, revision: state.personalPresentation.mailbox.emailRevision)
    }
    private var items: [MailboxSummary] {
        model.canPresent(in: state) && model.query == query ? model.items : []
    }
    private var title: String {
        if starredOnly { return localized("Starred") }
        if let labelID { return labels.first { $0.id == labelID }?.name ?? localized("Email") }
        return folder.title
    }

    private var showsColumns: Bool { windowSizeClass == .regular }
    private var reader: Destination? { path.last.flatMap { $0.isReader ? $0 : nil } }
    private var mailboxPath: [Destination] { reader == nil ? path : Array(path.dropLast()) }
    private var selectedEmail: EmailLocator? {
        if case .email(let route) = reader { return route.email }
        return nil
    }

    private func openReader(_ destination: Destination) {
        path = mailboxPath + [destination]
    }

    @ViewBuilder private func screen(_ destination: Destination, closeReader: (() -> Void)? = nil) -> some View {
        switch destination {
        case .folder, .starred, .label:
            emailList.id(state.emailNavigationRevision)
        case .account(let destination): MailboxAccountDestination(account: destination.account, mailbox: destination.mailbox)
        case .pending(let destination):
            PendingMailboxReadingView(email: destination.email, closeReader: closeReader) { restored = $0 }
        case .email(let route):
            MailboxThreadView(destination: route.email, exact: route.exact, showsColumns: showsColumns, closeReader: closeReader,
                newEmail: { composing = NewEmail(mailbox: $0) }) { removed in
                    moved.removeAll { removed.contains($0.email) }
                }
        }
    }

    private func mailboxStack(_ destinations: Binding<[Destination]>) -> some View {
        NavigationStack(path: destinations) {
            mailboxes
                .background(NativeTabReturnOnAppearance {
                    guard let revision = tabReturnRevision else { return }
                    tabReturnRevision = nil
                    guard revision == state.emailNavigationRevision, state.selectedTab == .email,
                          state.isAuthenticated, !state.accountPresentationUnavailable, path.isEmpty else { return }
                    withAnimation { path = [.folder(.inbox)] }
                })
                .navigationDestination(for: Destination.self) { screen($0) }
                .navigationDestination(isPresented: $scheduled) { MailboxScheduledSendsView() }
        }
    }

    @ViewBuilder private var navigation: some View {
        if showsColumns {
            NavigationSplitView {
                mailboxStack(Binding(get: { mailboxPath }, set: { if mailboxPath != $0 { path = $0 } }))
            } detail: {
                if let destination = reader {
                    screen(destination) {
                        if reader == destination { path = mailboxPath }
                    }
                    .id(destination)
                } else {
                    ContentUnavailableView(localized("Select an email"), systemImage: "envelope.open")
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            // The compact stack owns Back and forwards the same typed route
            // used by the detail column and notifications.
            mailboxStack($path)
        }
    }

    var body: some View {
        navigation
        .toolbar(!showsColumns && (editMode.isEditing || selectedEmail != nil) ? .hidden : .visible, for: .tabBar)
        // The window owns this sheet. iPadOS can move the reader between
        // columns while the same unsent draft stays on screen.
        .sheet(item: $composing) { entry in
            if let mailbox = entry.mailbox {
                if state.isAuthenticated, !state.accountPresentationUnavailable, mailbox.owner == state.currentMemberIdentity {
                    NavigationStack { MailboxEmailComposer(mailbox: mailbox) }
                }
            } else { MailboxComposeEntry() }
        }
        .sheet(item: $movingSelection) { captured in
            MailboxMovePicker(displays: captured.items.map(MailboxEmailDisplay.init(summary:)), ownerAccountID: captured.mailbox.accountID,
                onCancel: { movingSelection = nil }) { destination in
                movingSelection = nil
                guard captured.scope == state.personalPresentationScope,
                      captured.authorization == state.sessionAuthorizationContextID,
                      captured.accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision,
                      captured.mailbox == model.mailbox?.locator else { return }
                change(captured.items, .folder(destination))
            }
        }
        .sheet(item: $restored) { email in
            NavigationStack { MailboxEmailComposer(mailbox: email.mailbox, initialDraft: email.editableDraft, initialConnectionID: email.input.connectionID) }
        }
        .sheet(item: $resumedDraft, onDismiss: { Task { await reload() } }) { item in
            if let mailbox = model.mailbox { NavigationStack { MailboxEmailComposer(mailbox: mailbox, existingDraft: item.email) } }
        }
        .alert(localized("New label"), isPresented: $createsLabel) {
            TextField(localized("Name"), text: $labelName)
            Button(localized("Create")) { createLabel() }
            Button(localized("Cancel"), role: .cancel) { labelName = "" }
        }
        .modifier(MailboxDeleteConfirmation(selection: $deletion) { _, unconfirmed in
            finishEditing(); moved = []; failed = unconfirmed; deletionUnconfirmed = unconfirmed
            Task { await reload() }
        })
        .onChange(of: editMode) { if !editMode.isEditing { selection = [] } }
        .onChange(of: state.personalPresentationScope) { movingSelection = nil }
        .onChange(of: state.sessionAuthorizationContextID) { movingSelection = nil; composing = nil }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { movingSelection = nil; composing = nil }
        .onChange(of: identity.active) { _, active in if !active { movingSelection = nil; draftOpening = nil } }
        .onChange(of: path.first) { draftOpening = nil; search = ""; searchPresented = false; finishEditing() }
        .onChange(of: NavigationIdentity(selected: state.selectedTab == .email, revision: state.emailNavigationRevision)) { previous, current in
            // deliberate activation includes returning from another tab.
            // Programmatic destinations do not advance the activation revision.
            if !current.selected {
                search = ""; searchPresented = false
            } else if previous.revision != current.revision {
                search = ""; searchPresented = false; finishEditing()
                // The deliberate tap chooses once from this owner's retained
                // inventory. A later read cannot move the person to another screen.
                let inbox = model.prefersInbox(in: state)
                let replay = state.primaryDestinationWasReselected && inbox && path == [.folder(.inbox)]
                tabReturnRevision = replay ? current.revision : nil
                withAnimation { path = inbox && !replay ? [.folder(.inbox)] : [] }
            }
        }
        .onChange(of: state.personalPresentationScope) {
            tabReturnRevision = nil; model.clear(); resetNavigation(); composing = nil; restored = nil; resumedDraft = nil
            scheduled = false; mailboxList = .init(); moved = []; moveScope = nil; mailboxSetupFailed = false
        }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { model.clear(failed: true); mailboxList = .init(); moved = []; moveScope = nil; finishEditing() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { model.clear(failed: true); mailboxList = .init() } }
        .onChange(of: model.canPresent(in: state)) { _, available in if !available { mailboxList = .init() } }
        .onChange(of: state.requestedEmailDestination, initial: true) { _, destination in
            guard let destination else { return }
            path = [.folder(.inbox), .email(MailboxReaderRoute(email: destination, exact: true))]; state.requestedEmailDestination = nil
        }
        .task(id: accountsIdentity) {
            if accountsIdentity.active { await loadAccounts() }
            else { accountsRequestID = UUID(); accountsBusy = false }
        }
        .task(id: identity) {
            guard identity.active else { model.suspendReads(); return }
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await reload(explicitlyRequested: false)
        }
        .onDisappear { model.suspendReads(); finishEditing(); accountsRequestID = UUID(); accountsBusy = false }
    }

    private var accountsIdentity: AccountsReadIdentity {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            generation: state.presentationPublicationFence().generation,
            revision: state.personalPresentation.mailbox.mailboxAccessRevision,
            active: scenePhase == .active && identity.active)
    }
    private var accountInventory: MailboxPresentation.MailboxAccounts? { mailboxAccountInventory(state) }
    private var presentedMailboxes: MailboxListPresentation {
        model.canPresent(in: state) ? mailboxList : .init()
    }
    private var mailboxes: some View {
        List {
            if failed { filingFailure.id("mailboxes-filing-failure") }
            Section {
                ForEach(EmailFolder.allCases, id: \.self) { destination in
                    // Inbox is the primary destination even when its read is empty.
                    let empty = destination != .inbox && presentedMailboxes.emptyFolders.contains(destination)
                    mailboxDestination(.folder(destination), empty: empty) {
                        SwiftUI.Label {
                            Text(destination.title)
                        } icon: { Image(systemName: destination.symbol).foregroundStyle(Color.accentColor) }
                    }
                    .id("mailboxes-" + destination.rawValue).accessibilityIdentifier("email-mailbox-" + destination.rawValue)
                }
                mailboxDestination(.starred, empty: presentedMailboxes.emptyStarred) {
                    SwiftUI.Label {
                        Text(localized("Starred"))
                    } icon: { Image(systemName: "star").foregroundStyle(Color.accentColor) }
                }.accessibilityIdentifier("email-mailbox-starred")
                Button { scheduled = true } label: {
                    SwiftUI.Label {
                        Text(localized("Send Later")).foregroundStyle(Color.primary)
                    } icon: { Image(systemName: "clock").foregroundStyle(Color.accentColor) }
                }
                .accessibilityValue(model.hasEmptyScheduledRead(in: state) ? localized("Empty") : "")
                .accessibilityIdentifier("email-scheduled-mailbox")
            }
            currentAccounts
        }
        .resetParentListScroll()
        .navigationTitle(localized("Mailboxes")).navigationBarTitleDisplayMode(showsColumns ? .inline : .large)
        .refreshable { await reload() }
        // The primary app tabs own the bottom edge; Mail actions stay in its navigation bar.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(localized("New Email"), systemImage: "square.and.pencil") { composing = NewEmail() }
                    .accessibilityIdentifier("inbox-compose")
            }
        }
    }

    // Account owns provider discovery;
    // Mailboxes retains the current accounts and their exact management.
    @ViewBuilder private var currentAccounts: some View {
        if let saved = accountInventory {
            Section(localized("Accounts")) {
                ForEach(MailboxEmailAccount.current(mailbox: saved.mailbox, managed: saved.managed,
                                                   receiving: saved.receiving, sending: saved.sending)) { account in
                    mailboxDestination(.account(.init(mailbox: saved.mailbox, account: account))) {
                        MailboxAccountLabel(account: account)
                    }.accessibilityIdentifier("email-account-" + account.id)
                }
            }
        } else if accountsBusy {
            ProgressView().accessibilityLabel(localized("Loading email accounts"))
        }
        if accountsFailed {
            Section {
                Text(localized("Couldn’t refresh email accounts.")).foregroundStyle(.secondary)
                Button(localized("Try again")) { Task { await loadAccounts() } }.disabled(accountsBusy)
                    .accessibilityIdentifier("email-accounts-refresh")
            }
        }
    }

    // A destination tap pushes the existing path without retaining a selected
    // navigation-link row when Mailboxes is shown again. List owns the press.
    private func mailboxDestination<Content: View>(_ destination: Destination, empty: Bool = false,
                                                   @ViewBuilder label: () -> Content) -> some View {
        Button { path.append(destination) } label: {
            HStack {
                label().foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel)).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .accessibilityValue(empty ? localized("Empty") : "")
    }

    private var emailRows: some View {
        // Native row Buttons push the existing typed stack. The date line owns
        // its only disclosure; List must not add a vertically centred accessory.
        // A selection binding belongs only to explicit bulk editing.
        List(selection: editMode.isEditing ? $selection : nil) {
            if failed { filingFailure }

            if (folder == .inbox || folder == .sent), labelID == nil, !starredOnly, search.isEmpty {
                ForEach(state.personalPresentation.mailbox.pendingMailboxEmails.filter { !$0.isFinished }) { email in
                    let destination = Destination.pending(PendingDestination(email: email))
                    Button { openReader(destination) } label: {
                        MailboxEmailSummary(display: MailboxEmailDisplay(pending: email), ownerAccountID: email.mailbox.owner.accountID, showsDisclosure: !showsColumns,
                            statusText: email.status == .needsCheck ? localized("Sending not confirmed") :
                                email.status == .rejected ? localized("Email was not sent") : nil)
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(showsColumns && reader == destination ? Color(uiColor: .secondarySystemFill) : nil)
                    .accessibilityAddTraits(showsColumns && reader == destination ? .isSelected : [])
                    .accessibilityIdentifier("pending-email-" + email.id)
                    .accessibilityAction(named: Text(localized("Search"))) { searchPresented = true }
                }
            }
            ForEach(items) { item in
                Group {
                    if item.isDraft, let mailbox = model.mailbox {
                        Button { openDraft(item, mailbox: mailbox) } label: { row(item) }.buttonStyle(.plain)
                    } else if editMode.isEditing { row(item).tag(item.id) }
                    else if let mailbox = model.mailbox {
                        let locator = item.locator(in: mailbox)
                        let selected = showsColumns && selectedEmail == locator
                        Button { openReader(.email(MailboxReaderRoute(email: locator, exact: !search.isEmpty))) } label: {
                            row(item).foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(selected ? Color(uiColor: .secondarySystemFill) : nil)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .accessibilityIdentifier("inbox-message-" + item.id)
                .accessibilityAction(named: Text(localized("Search"))) { searchPresented = true }
                .accessibilityValue(item.organization.read ? "" : localized("Unread"))
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !item.isDraft {
                        if item.organization.folder == .trash {
                            NativeFilingButton(presentation: .returnTo(localized("Inbox"))) {
                                change([item], .folder(.inbox))
                            }.labelStyle(.titleAndIcon).accessibilityIdentifier("email-swipe-inbox")
                            NativeFilingButton(presentation: .deletePermanently, role: .destructive) { requestDeletion([item]) }
                                .labelStyle(.titleAndIcon).accessibilityIdentifier("email-swipe-delete-permanently")
                        } else {
                            let archived = item.organization.folder == .archive
                            let action = archived ? NativeFilingPresentation.returnTo(localized("Inbox")) : .archive
                            NativeFilingButton(presentation: action) {
                                change([item], .folder(archived ? .inbox : .archive))
                            }.labelStyle(.titleAndIcon).accessibilityIdentifier(archived ? "email-swipe-inbox" : "email-swipe-archive")
                            NativeFilingButton(presentation: .delete, role: .destructive) { change([item], .folder(.trash)) }
                                .labelStyle(.titleAndIcon).accessibilityIdentifier("email-swipe-delete")
                        }
                    } else if item.delivery.state?.kind == .editing, let mailbox = model.mailbox {
                        Button(localized("Discard draft"), systemImage: "trash", role: .destructive) {
                            discardDraft(item, mailbox: mailbox)
                        }
                    }
                }
                .swipeActions(edge: .leading) {
                    if !item.isDraft {
                        let isJunk = item.organization.folder == .junk
                        Button { change([item], .folder(isJunk ? .inbox : .junk)) } label: {
                            SwiftUI.Label(isJunk ? NativeFilingPresentation.returnTo(localized("Inbox")).title : localized("Move to Junk"),
                                systemImage: isJunk ? NativeFilingPresentation.returnTo(localized("Inbox")).symbol : "exclamationmark.shield")
                        }.tint(isJunk ? .green : .orange).accessibilityIdentifier(isJunk ? "email-swipe-not-junk" : "email-swipe-spam")
                    }
                }
                .contextMenu {
                    if !item.isDraft {
                    let returning = item.organization.folder == .archive || item.organization.folder == .trash
                    NativeFilingButton(presentation: returning ? .returnTo(localized("Inbox")) : .archive) {
                        change([item], .folder(returning ? .inbox : .archive))
                    }.labelStyle(.titleAndIcon)
                    if item.organization.folder == .junk {
                        let restore = NativeFilingPresentation.returnTo(localized("Inbox"))
                        NativeFilingButton(presentation: restore) { change([item], .folder(.inbox)) }
                            .labelStyle(.titleAndIcon)
                            .accessibilityIdentifier("email-not-junk")
                    }
                    Button(localized(item.organization.read ? "Mark unread" : "Mark read"), systemImage: "envelope") {
                        change([item], .read(!item.organization.read))
                    }
                    Button(localized(item.organization.starred ? "Unstar" : "Star"), systemImage: "star") {
                        change([item], .star(!item.organization.starred))
                    }
                    Button(NativeFilingPresentation.move.title, systemImage: NativeFilingPresentation.move.symbol) {
                        requestMove([item])
                    }
                    labelMenu([item])
                    if item.organization.folder == .trash {
                        NativeFilingButton(presentation: .deletePermanently, role: .destructive) { requestDeletion([item]) }.labelStyle(.titleAndIcon)
                    } else {
                        NativeFilingButton(presentation: .delete, role: .destructive) { change([item], .folder(.trash)) }.labelStyle(.titleAndIcon)
                    }
                    }
                }
            }
            if model.failed && model.loaded {
                Button(localized("Try again")) { Task { await reload() } }
                    .accessibilityIdentifier("inbox-retry")
            } else if model.capacityReached {
                Text(localized("Use Search to find earlier email.")).font(.footnote).foregroundStyle(.secondary)
            } else if model.nextBefore != nil && !model.busy {
                Button(localized("Load more")) { Task { if await model.load(state, query: query, more: true) { mailboxList.update(from: model, state: state) } } }
                    .accessibilityIdentifier("inbox-load-more")
            }
        }
        .environment(\.editMode, $editMode)
        .listStyle(.plain)
        .overlay {
            if items.isEmpty, mailboxSetupScope == state.personalPresentationScope || (model.busy && !model.loaded) {
                ProgressView()
            } else if items.isEmpty, state.personalPresentation.mailbox.needsMailboxSetup {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Set up Email"), systemImage: "envelope")
                } description: {
                    if mailboxSetupFailed { Text(localized("This action could not be completed. Try again.")) }
                } actions: {
                    Button(localized("Create mailbox")) { Task { await createMailbox() } }
                        .accessibilityIdentifier("inbox-create-mailbox")
                }
            } else if items.isEmpty, model.failed, !model.loaded {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Email unavailable"), systemImage: "envelope.badge")
                } actions: { Button(localized("Try again")) { Task { await reload() } } }
            } else if items.isEmpty, model.query == query, model.loaded, model.nextBefore == nil,
               !model.capacityReached, state.personalPresentation.mailbox.pendingMailboxEmails.allSatisfy(\.isFinished) {
                if search.isEmpty, folder == .inbox, labelID == nil, !starredOnly {
                    EmptyCollectionView(title: localized("No email yet"), systemImage: "envelope")
                } else if folder == .drafts && search.isEmpty {
                    EmptyCollectionView(title: localized("No drafts"), systemImage: "doc.text",
                        actionTitle: localized("New Email"), actionIdentifier: "empty-drafts-compose") { composing = NewEmail() }
                } else {
                    ContentUnavailableView(localized("No results"), systemImage: "envelope")
                }
            }
        }
    }

    private var emailList: some View {
        emailRows
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(showsColumns ? .inline : .large)
        .modifier(CollapsedListSearch(text: $search, isPresented: $searchPresented,
            enabled: state.selectedTab == .email && (!presentedMailboxes.emptyFolders.contains(.inbox) ||
                !items.isEmpty || !search.isEmpty || searchPresented ||
                folder != .inbox || starredOnly || labelID != nil ||
                model.nextBefore != nil || model.capacityReached ||
                state.personalPresentation.mailbox.pendingMailboxEmails.contains { $0.mailbox.owner == state.currentMemberIdentity && !$0.isFinished })))
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if !moved.isEmpty, moveScope == state.personalPresentationScope {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Undo Move"), systemImage: "arrow.uturn.backward") { undoMove() }
                        .disabled(changing).accessibilityIdentifier("email-undo-move")
                }
            }
            if items.contains(where: { !$0.isDraft }) || editMode.isEditing {
                NativeFilingSelectionButton(editMode: $editMode, accessibilityIdentifier: "inbox-edit")
            }
            if !editMode.isEditing && (!showsColumns || selectedEmail == nil) {
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("New Email"), systemImage: "square.and.pencil") { composing = NewEmail() }
                        .accessibilityIdentifier("inbox-compose")
                }
            }
        }
        .toolbar {
            if editMode.isEditing {
                ToolbarItemGroup(placement: .bottomBar) {
                    let selected = items.filter { selection.contains($0.id) }
                    let returning = folder == .archive || folder == .trash
                    NativeFilingButton(presentation: returning ? .returnTo(localized("Inbox")) : .archive, selectionToolbar: true) {
                        change(selected, .folder(returning ? .inbox : .archive))
                    }
                    .disabled(selected.isEmpty || changing)
                    .accessibilityIdentifier(returning ? "email-selection-restore" : "email-selection-archive")
                    Spacer()
                    Menu {
                        Button(localized("Mark read")) { change(selected, .read(true)) }
                        Button(localized("Mark unread")) { change(selected, .read(false)) }
                        Button(localized("Star")) { change(selected, .star(true)) }
                        Button(localized("Unstar")) { change(selected, .star(false)) }
                        Divider()
                        labelMenu(selected).accessibilityIdentifier("email-selection-labels")
                    } label: { NativeFilingToolbarLabel(title: localized("Mark"), symbol: "envelope") }
                    .disabled(selected.isEmpty || changing).accessibilityIdentifier("email-selection-mark")
                    Spacer()
                    Button { requestMove(selected) } label: {
                        NativeFilingToolbarLabel(title: NativeFilingPresentation.move.title, symbol: NativeFilingPresentation.move.symbol)
                    }
                    .disabled(selected.isEmpty || changing).accessibilityIdentifier("email-selection-move")
                    Spacer()
                    let permanent = !selected.isEmpty && selected.allSatisfy { $0.organization.folder == .trash }
                    let removal = permanent ? NativeFilingPresentation.deletePermanently : .delete
                    NativeFilingButton(presentation: removal, role: .destructive, selectionToolbar: true) {
                        if permanent { requestDeletion(selected) } else { change(selected, .folder(.trash)) }
                    }.disabled(selected.isEmpty || changing).accessibilityIdentifier("email-selection-delete")
                }
            }
        }
        .modifier(EmailContactPhotoWindow(refresh: emailPhotoRefresh))
        .refreshable { emailPhotoRefresh = UUID(); await reload() }
    }

    private var filingFailure: some View {
        HStack {
            Text(localized(deletionUnconfirmed ? "Deletion wasn’t confirmed. Refresh email before trying again." : "Couldn’t update this email")).font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button(localized("Dismiss"), systemImage: "xmark") { failed = false }.labelStyle(.iconOnly)
        }.accessibilityIdentifier("email-filing-error")
    }

    private func row(_ item: MailboxSummary) -> some View {
        MailboxEmailSummary(display: MailboxEmailDisplay(summary: item), ownerAccountID: model.mailbox?.owner.accountID,
            isDraft: item.isDraft, unread: !item.organization.read, starred: item.organization.starred,
            showsDisclosure: !showsColumns && !editMode.isEditing && !item.isDraft,
            statusText: item.delivery.status == .failed ? localized("Email was not sent") :
                item.delivery.status == .unconfirmed ? localized("Sending not confirmed") : nil)
    }

    private func openDraft(_ item: MailboxSummary, mailbox: Mailbox) {
        let scope = state.personalPresentationScope
        let locator = item.locator(in: mailbox)
        guard draftOpening != locator else { return }
        draftOpening = locator
        Task {
            defer { if draftOpening == locator { draftOpening = nil } }
            do {
                let value = try await state.personalPresentation.mailbox.mailboxEmail(locator, mailbox: mailbox)
                guard draftOpening == locator, scope == state.personalPresentationScope, model.canPresent(in: state),
                      value.email.savedDraft != nil else { return }
                resumedDraft = value
            } catch { if draftOpening == locator, scope == state.personalPresentationScope { failed = true } }
        }
    }

    private func discardDraft(_ item: MailboxSummary, mailbox: Mailbox) {
        let scope = state.personalPresentationScope
        Task {
            do {
                let value = try await state.personalPresentation.mailbox.mailboxEmail(item.locator(in: mailbox), mailbox: mailbox)
                guard scope == state.personalPresentationScope, model.canPresent(in: state) else { return }
                guard let draft = value.email.savedDraft, draft.stage == .editing, draft.revision == item.delivery.revision else {
                    await reload(); failed = true; return
                }
                try await state.personalPresentation.mailbox.discardMailboxDraft(mailbox: mailbox, saved: value.email)
                await reload()
            } catch { if scope == state.personalPresentationScope { failed = true } }
        }
    }

    private func labelMenu(_ items: [MailboxSummary]) -> some View {
        Menu(NativeFilingPresentation.labels.title, systemImage: NativeFilingPresentation.labels.symbol) {
            ForEach(labels) { label in
                let appliesToAll = !items.isEmpty && items.allSatisfy { $0.organization.labelIDs.contains(label.id) }
                Toggle(label.name, isOn: Binding(get: { appliesToAll }, set: { adding in
                    change(items.map { item in
                        var ids = item.organization.labelIDs.filter { $0 != label.id }
                        if adding { ids.append(label.id) }
                        return (item, .labels(ids))
                    })
                })).disabled(!appliesToAll && items.contains { !$0.organization.labelIDs.contains(label.id) && $0.organization.labelIDs.count >= 16 })
            }
            Button(localized("Remove labels")) { change(items, .labels([])) }
            Button(localized("New label"), systemImage: "tag.badge.plus") { createsLabel = true }
                .accessibilityIdentifier("email-create-label")
        }
    }
    private func finishEditing() { selection = []; editMode = .inactive }
    private func resetNavigation() {
        draftOpening = nil
        search = ""; searchPresented = false
        path = model.prefersInbox(in: state) ? [.folder(.inbox)] : []
        finishEditing()
    }
    private func createMailbox() async {
        let scope = state.personalPresentationScope
        guard mailboxSetupScope != scope else { return }
        mailboxSetupScope = scope
        mailboxSetupFailed = false
        defer { if mailboxSetupScope == scope { mailboxSetupScope = nil } }
        do {
            try await state.personalPresentation.mailbox.createMailbox()
        } catch {
            if scope == state.personalPresentationScope, !(error is CancellationError) { mailboxSetupFailed = true }
        }
        // Read the real mailbox after an unconfirmed response before offering another write.
        guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
        await reload()
    }

    private func reload(explicitlyRequested: Bool = true) async {
        let scope = state.personalPresentationScope
        guard await model.load(state, query: query, explicitlyRequested: explicitlyRequested),
              scope == state.personalPresentationScope, !Task.isCancelled, model.canPresent(in: state) else { return }
        mailboxList.update(from: model, state: state)
        if let values = try? await state.ownEmailLabels(), scope == state.personalPresentationScope,
           model.canPresent(in: state), !Task.isCancelled { model.labels = values }
        try? await state.personalPresentation.mailbox.refreshPendingMailboxEmails()
        guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
        mailboxList.update(from: model, state: state)
    }
    private func accountsCurrent(_ captured: AccountsReadIdentity, request: UUID) -> Bool {
        request == accountsRequestID && captured == accountsIdentity && state.isAuthenticated &&
            !state.accountPresentationUnavailable && !Task.isCancelled
    }
    private func loadAccounts() async {
        guard accountsIdentity.active else { return }
        let captured = accountsIdentity
        let request = UUID(); accountsRequestID = request
        accountsBusy = true; accountsFailed = false
        defer { if request == accountsRequestID { accountsBusy = false } }
        let failure = await refreshMailboxAccounts(state, scope: captured.scope) {
            accountsCurrent(captured, request: request)
        }
        guard accountsCurrent(captured, request: request) else { return }
        accountsFailed = failure
    }
    private func requestMove(_ items: [MailboxSummary]) {
        guard !items.isEmpty, !changing, model.canPresent(in: state), let mailbox = model.mailbox,
              items.allSatisfy({ !$0.isDraft && $0.mailboxID == mailbox.id }) else { return }
        movingSelection = MoveSelection(items: items, mailbox: mailbox.locator,
            scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            accessRevision: state.personalPresentation.mailbox.mailboxAccessRevision)
    }
    private func requestDeletion(_ items: [MailboxSummary]) {
        guard model.canPresent(in: state), let mailbox = model.mailbox else { return }
        deletion = MailboxDeletionSelection(mailbox: mailbox, summaries: items, state: state)
    }
    private func change(_ items: [MailboxSummary], _ change: MailboxEmailChange) {
        self.change(items.map { ($0, change) })
    }
    private func change(_ changes: [(MailboxSummary, MailboxEmailChange)]) {
        guard !changing, let mailbox = model.mailbox, model.canPresent(in: state),
              let projection = model.project(changes, state: state) else { return }
        let scope = state.personalPresentationScope
        if changes.contains(where: { if case .folder = $0.1 { true } else { false } }) { moved = []; moveScope = scope }
        changing = true; failed = false
        finishEditing()
        Task {
            var confirmed: [MailboxEmailPresentation] = []
            defer {
                // Also retire the reservation on cancellation or scope departure.
                // A completed result has already retired it, so this is a no-op.
                model.finish(projection, confirmed: confirmed, state: state)
                changing = false
            }
            do {
                for (item, change) in changes {
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    let value = try await state.personalPresentation.mailbox.changeMailboxEmail(item.locator(in: mailbox), mailbox: mailbox, change: change)
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    confirmed.append(value)
                    if case let .folder(destination) = change,
                       let move = MailboxFolderMove(mailbox: mailbox, summary: item, destination: destination) {
                        moved.append(move)
                    }
                }
                model.finish(projection, confirmed: confirmed, state: state)
                if await model.load(state, query: query, explicitlyRequested: false) { mailboxList.update(from: model, state: state) }
            } catch {
                guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                let unconfirmed = changes.dropFirst(confirmed.count).first?.0
                let unavailable = (error as? BasstokAPIError)?.status == 404 ? unconfirmed?.locator(in: mailbox) : nil
                model.finish(projection, confirmed: confirmed, unavailable: unavailable, state: state)
                if model.query != query { _ = await model.load(state, query: query, explicitlyRequested: false) }
                failed = true
            }
        }
    }
    private func undoMove() {
        guard !changing, let scope = moveScope, scope == state.personalPresentationScope else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                while let move = moved.last {
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    let current = try await state.personalPresentation.mailbox.mailboxEmail(move.email, mailbox: move.mailbox)
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    // A known later move wins. The ordinary folder API retains its
                    // normal last-writer semantics for races after this read.
                    if current.email.organization.folder == move.destination {
                        _ = try await state.personalPresentation.mailbox.changeMailboxEmail(move.email, mailbox: move.mailbox, change: .folder(move.previous))
                    }
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    moved.removeLast()
                }
                await reload()
            } catch { if scope == state.personalPresentationScope, !Task.isCancelled { failed = true } }
        }
    }
    private func createLabel() {
        let scope = state.personalPresentationScope
        Task {
            do {
                guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                let label = try await state.createEmailLabel(name: labelName, requestID: labelRequestID)
                guard scope == state.personalPresentationScope, model.canPresent(in: state), !Task.isCancelled else { return }
                model.labels.append(label); labelName = ""; labelRequestID = UUID().uuidString.lowercased()
            } catch { if scope == state.personalPresentationScope, !Task.isCancelled { failed = true } }
        }
    }
}



// Accepted sends use the same ordinary list row, without inventing an Email.
private struct MailboxEmailSummary: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let display: MailboxEmailDisplay
    let ownerAccountID: String?
    var isDraft = false
    var unread = false
    var starred = false
    var showsDisclosure = false
    var statusText: String? = nil

    private var metadataLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    var body: some View {
        let counterpart = EmailAddressPresentation(display.showsRecipient ? display.recipientSummary : display.sender)
        HStack(alignment: .top, spacing: 12) {
            Group {
                if isDraft {
                    Image(systemName: "doc.text").font(.title2).foregroundStyle(.secondary)
                        .frame(width: AvatarLayout.listSize, height: AvatarLayout.listSize).accessibilityHidden(true)
                } else {
                    EmailAvatar(name: counterpart.name ?? counterpart.address, address: counterpart.address, brandAssetID: display.brandAssetID, contactAddress: display.contactPhotoAddress)
                        .environment(\.assetOwnerAccountID, ownerAccountID)
                }
            }
            .overlay(alignment: .topLeading) {
                UnreadIndicator(unread: unread)
            }
            VStack(alignment: .leading, spacing: 4) {
                metadataLayout {
                    Text(verbatim: counterpart.name ?? (counterpart.address.isEmpty && isDraft ? localized("No recipient") : counterpart.address))
                        .font(.headline).lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("email-summary-sender-" + display.accessibilityKey)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if starred { Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel(localized("Starred")) }
                        Text(display.date.basstokRelativeText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .accessibilityIdentifier("email-summary-time-" + display.accessibilityKey)
                        if showsDisclosure {
                            InboxDisclosureMark()
                        }
                    }.fixedSize(horizontal: true, vertical: false)
                }
                Text(verbatim: display.heading)
                    .font(.subheadline).lineLimit(1).accessibilityIdentifier("email-summary-subject-" + display.accessibilityKey)
                Text(verbatim: statusText ?? display.preview)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    .accessibilityIdentifier("email-summary-preview-" + display.accessibilityKey)
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, 5).contentShape(Rectangle())
    }
}


// Mail's account list owns navigation; connecting an external account reuses
// the existing owner-authorized form. Inspection never chooses a From address.
private extension MailboxEmailAccount {
    var serviceSummary: String {
        switch self {
        case .basstok: localized("Receiving and sending")
        case let .receiving(_, sender): localized(sender?.canSend == true ? "Receiving and sending" : "Receiving")
        case .sending: localized("Sending")
        }
    }
}

private struct MailboxEmailAccountInspection: View {
    enum Account { case basstok(String), sending(String, address: String) }
    let mailbox: Mailbox
    let account: Account
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var address: String?
    @State private var sending: Bool?
    @State private var receiving: Bool?
    @State private var loaded = false
    @State private var failed = false
    @State private var requestID = UUID()
    @State private var retry: Task<Void, Never>?
    private var isManaged: Bool { if case .basstok = account { return true }; return false }

    init(mailbox: Mailbox, account: Account) {
        self.mailbox = mailbox; self.account = account
        switch account {
        case let .basstok(address), let .sending(_, address): _address = State(initialValue: address)
        }
    }

    var body: some View {
        Form {
            Section {
                if isManaged {
                    NavigationLink {
                        AccountNameEditor().id(state.sessionAuthorizationContextID)
                    } label: {
                        LabeledContent(localized("Name"), value: state.ownDisplayName ?? localized("Not set"))
                    }.accessibilityIdentifier("email-account-edit-name")
                }
                LabeledContent(localized("Email"), value: presentedAddress ?? (loaded || rememberedReadiness != nil ? localized("Not assigned") : ""))
                    .textSelection(.enabled).accessibilityIdentifier("email-account-address")
            }
            Section {
                LabeledContent(localized("Sending"), value: readiness(sending ?? rememberedReadiness?.sending))
                    .accessibilityIdentifier("email-account-sending")
                if isManaged {
                    LabeledContent(localized("Receiving"), value: readiness(receiving ?? rememberedReadiness?.receiving))
                        .accessibilityIdentifier("email-account-receiving")
                }
            }
            if failed {
                Section {
                    Text(localized("Couldn’t check this account.")).foregroundStyle(.secondary)
                    Button(localized("Try again")) { retry?.cancel(); retry = Task { await load() } }.accessibilityIdentifier("email-account-refresh")
                }
            }
        }
        .navigationTitle(isManaged
            ? MailboxEmailAccount.basstok(address: presentedAddress ?? "").displayTitle(name: state.ownDisplayName, handle: state.member?.handle)
            : localized("Account"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onChange(of: state.personalPresentationScope) { clear(); dismiss() }
        .onChange(of: state.sessionAuthorizationContextID) { clear(); dismiss() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clear(); dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clear(); dismiss() } }
        .onDisappear { retry?.cancel(); requestID = UUID() }
    }
    private var presentedAddress: String? {
        if loaded { return address }
        guard let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: state.personalPresentationScope),
              saved.mailbox.locator == mailbox.locator, saved.mailbox.owner == state.currentMemberIdentity else { return address }
        if case .basstok = account { return saved.managed?.address ?? address }
        return address
    }
    private var rememberedReadiness: (sending: Bool?, receiving: Bool?)? {
        guard !failed, let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: state.personalPresentationScope),
              saved.mailbox.locator == mailbox.locator, saved.mailbox.owner == state.currentMemberIdentity else { return nil }
        switch account {
        case .basstok: return saved.managed.map { ($0.canSend, $0.canReceive) }
        case let .sending(id, _):
            guard let value = saved.sending else { return nil }
            return (value.senders.first { $0.connectionID == id && $0.method != .basstok }?.canSend, nil)
        }
    }
    private func readiness(_ value: Bool?) -> String {
        guard let value else { return failed ? localized("Couldn’t check") : loaded || rememberedReadiness != nil ? localized("Not ready") : "" }
        return localized(value ? "Ready" : "Not ready")
    }
    private func clear() { retry?.cancel(); requestID = UUID(); address = nil; sending = nil; receiving = nil; loaded = false; failed = false }
    private func load() async {
        let context = state.sessionAuthorizationContextID, scope = state.personalPresentationScope
        let fence = state.presentationPublicationFence()
        let revision = state.personalPresentation.mailbox.mailboxAccessRevision
        let request = UUID(); requestID = request
        func current() -> Bool {
            request == requestID && !Task.isCancelled && state.canPublishPresentation(fence) && context == state.sessionAuthorizationContextID && scope == state.personalPresentationScope &&
                revision == state.personalPresentation.mailbox.mailboxAccessRevision && mailbox.owner == state.currentMemberIdentity &&
                state.isAuthenticated && !state.accountPresentationUnavailable
        }
        guard current() else { clear(); return }
        if !loaded, let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: scope), saved.mailbox.locator == mailbox.locator {
            switch account {
            case .basstok:
                if let value = saved.managed { address = value.address; sending = value.canSend; receiving = value.canReceive; loaded = true }
            case let .sending(id, _):
                if let value = saved.sending {
                    let sender = value.senders.first { $0.connectionID == id && $0.method != .basstok }
                    address = sender?.address; sending = sender?.canSend; loaded = true
                }
            }
        }
        failed = false
        do {
            switch account {
            case .basstok:
                let value = try await state.managedEmail()
                guard current() else { return }
                address = value.address; sending = value.canSend; receiving = value.canReceive
                state.personalPresentation.mailbox.storeMailboxAccounts(mailbox: mailbox, scope: scope, managed: value)
            case let .sending(id, _):
                let value = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox)
                guard current() else { return }
                let sender = value.senders.first { $0.connectionID == id && $0.method != .basstok }
                address = sender?.address; sending = sender?.canSend
            }
            loaded = true
        } catch { if current() {
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                state.personalPresentation.mailbox.discardMailboxAccounts(); clear(); failed = true
            } else { failed = true }
        } }
    }
}



// Apple Mail's provider-first Add Account, then its browser or manual form. Receiving
// and sending retain explicit consent, owner-authorized operations and results.
struct MailboxImportView: View {
    enum Account { case connect, receiving(String, sendingID: String?), sending(String) }
    enum Entry: String, CaseIterable, Hashable { case google, microsoft, yahoo, icloud, proton, other }
    private enum ProviderChoice { case automatic, direct(MailboxOAuthProvider), provider(MailboxOAuthProvider), other }
    var account: Account = .connect
    var embedded = false
    private var entry: Entry?
    private var onCompletion: (() -> Void)?
    private var onClose: (() -> Void)?
    private enum AccountField: Hashable { case address, incomingHost, incomingUsername, incomingPassword, outgoingHost, outgoingUsername, outgoingPassword }
    @FocusState private var focusedAccountField: AccountField?
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var providerBrowser: any ProviderBrowsing = {
        return ProviderBrowser()
    }()
    @State private var browsing = false
    @State private var mailbox: Mailbox?
    @State private var receiving: MailboxReceiving?
    @State private var sending: EmailSending?
    @State private var scope: PersonalPresentation.Scope?
    @State private var authorizationID: UUID?
    @State private var accessRevision: UInt64?
    @State private var address = ""
    @State private var showsAccountDetails = false
    @State private var showsEmailAddress = false
    @State private var closesAfterEntry = false
    @State private var providerChoice = ProviderChoice.automatic
    @State private var receives = true
    @State private var sends = false
    @State private var incomingDraftAddress = ""
    @State private var host = ""
    @State private var username = ""
    @State private var password = ""
    @State private var port: UInt16 = 993
    @State private var smtp = MailboxSmtpDraft()
    @State private var smtpSetup: EmailSending.Setup?
    @State private var editingSender: EmailSending.Sender?
    @State private var selectionMissing = false
    @State private var receivingFailure: String?
    @State private var sendingFailure: String?
    @State private var loadingFailure = false
    @State private var uncertainReceiving = false
    @State private var uncertainSending = false
    @State private var busy = false
    @State private var preparing = false
    @State private var disconnectingReceiving = false
    @State private var disconnectingSending = false
    @State private var showsOtherOptions = false
    @State private var operation: Task<Void, Never>?
    @State private var preparation: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var operationGeneration = UUID()

    init(account: Account = .connect, embedded: Bool = false, entry: Entry? = nil,
         onCompletion: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
        self.account = account; self.embedded = embedded; self.entry = entry; self.onCompletion = onCompletion
        self.onClose = onClose
        let choice: ProviderChoice
        switch entry {
        case .google: choice = .direct(.google)
        case .microsoft: choice = .direct(.microsoft)
        case .icloud, .yahoo: choice = .other
        case .proton, .other, nil: choice = .automatic
        }
        _providerChoice = State(initialValue: choice)
        let direct: Bool
        switch (account, entry) {
        case (.connect, .google), (.connect, .microsoft): direct = true
        default: direct = false
        }
        _sends = State(initialValue: direct)
    }

    private var current: Bool {
        scope == state.personalPresentationScope && authorizationID == state.sessionAuthorizationContextID &&
            accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision && mailbox?.owner == state.currentMemberIdentity &&
            state.isAuthenticated && !state.accountPresentationUnavailable
    }
    private var normalizedAddress: String? {
        newMessageEmailAddress(address).flatMap { personalEmailRecipients($0)?.first }
    }
    private var incomingInput: MailboxImportInput? {
        guard receives, receiving?.connection == nil, let setup = receiving?.setup,
              setup.address == normalizedAddress, usesManualSettings else { return nil }
        let input = MailboxImportInput(address: setup.address, host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username, password: password, port: port)
        return input.isValid ? input : nil
    }
    private var selectedAccountReadUnknown: Bool {
        switch account {
        case .connect: false
        case .receiving: receiving == nil
        case .sending: sending == nil
        }
    }
    private var selectedProvider: MailboxOAuthProvider? {
        guard receives else { return nil }
        switch providerChoice {
        case .other: return nil
        case let .direct(provider): return provider
        case let .provider(provider): return normalizedAddress == nil ? nil : provider
        case .automatic:
            guard let setup = receiving?.setup, setup.address == normalizedAddress else { return nil }
            return setup.suggestedProvider
        }
    }
    private var directProvider: MailboxOAuthProvider? {
        if case let .direct(provider) = providerChoice { return provider }; return nil
    }
    private var requestedProviderAddress: String? { directProvider == nil ? normalizedAddress : nil }
    private var usesManualSettings: Bool { selectedProvider == nil }
    private var usesBrowserAuthentication: Bool { receiving?.authorization != nil || selectedProvider != nil }
    private func browserAvailable(_ provider: MailboxOAuthProvider) -> Bool {
        (provider == .google ? receiving?.googleAvailable : receiving?.microsoftAvailable) == true
    }
    private var selectedReady: Bool {
        return !selectedAccountReadUnknown && (receives || sends) && (!receives || receiving?.canManage == true) && (!sends || sending?.canManage == true) &&
            (!receives || receiving?.connection != nil || incomingInput != nil) &&
            (!sends || smtpSetup?.address == normalizedAddress && smtp.configuration != nil) &&
            (!receives || !uncertainReceiving) && (!sends || !uncertainSending) &&
            (incomingInput != nil || sends)
    }
    private var accountDetailsVisible: Bool { !isAdding || showsAccountDetails || directProvider != nil }
    private var canSave: Bool {
        current && !selectionMissing && !selectedAccountReadUnknown && accountDetailsVisible &&
            directProvider == nil && !usesBrowserAuthentication && !address.isEmpty && (editingSender == nil || editingSender?.method == .smtp)
    }
    private var additionPurpose: String {
        let purpose = localized(receiving?.connection == nil
            ? "Read this account’s email in Basstok, with optional sending from the same address."
            : "Send email from this address in Basstok.")
        guard !accountDetailsVisible else { return purpose }
        switch entry {
        case .icloud: return purpose + "\n" + localized("You’ll need an app-specific password from Apple.")
        case .yahoo: return purpose + "\n" + localized("Yahoo Mail uses manual setup with your mail settings and an app password.")
        default: return purpose
        }
    }

    var body: some View {
        Group {
            if entry == .proton {
                ProtonMailConnectView(mailbox: nil)
            } else if isAdding && entry == nil {
                Form {
                    if current, let mailbox {
                        Section {
                            providerEntry(.icloud, choice: .other)
                            browserProviderEntry(.google)
                            browserProviderEntry(.microsoft)
                            providerEntry(.yahoo, choice: .other)
                            NavigationLink { ProtonMailConnectView(mailbox: mailbox) } label: {
                                MailboxAccountProviderLabel(entry: .proton)
                            }.accessibilityIdentifier("email-account-provider-proton")
                            providerEntry(.other, choice: .automatic)
                        } header: { Text(localized("Choose your provider")).textCase(nil) }
                          footer: { Text(localized("Use an email account you already have.")) }
                    } else if busy { ProgressView() }
                    if loadingFailure {
                        connectionFailures
                        Button(localized("Refresh connections")) { load(refreshSetup: true) }
                            .accessibilityIdentifier("email-connect-refresh")
                    }
                }
                .navigationTitle(localized("Add Account")).navigationBarTitleDisplayMode(.inline)
                .navigationDestination(isPresented: $showsEmailAddress) { accountForm }
                .onAppear {
                    if closesAfterEntry { closesAfterEntry = false; dismiss() }
                    else { load() }
                }
                .onChange(of: state.personalPresentationScope) { closeAfterAccessChange() }
                .onChange(of: state.sessionAuthorizationContextID) { closeAfterAccessChange() }
                .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { closeAfterAccessChange() }
                .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { closeAfterAccessChange() } }
                .onDisappear { if !showsEmailAddress { clear() } }
            } else { accountForm }
        }
    }
    private func providerEntry(_ entry: Entry, choice: ProviderChoice) -> some View {
        Button {
            if case .direct = choice {
                receives = receiving?.connection == nil; sends = true
            }
            providerChoice = choice; clearPasswords(); showsEmailAddress = true
        } label: {
            HStack {
                MailboxAccountProviderLabel(entry: entry)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }.accessibilityIdentifier("email-account-provider-" + entry.rawValue)
    }
    @ViewBuilder private func browserProviderEntry(_ provider: MailboxOAuthProvider) -> some View {
        let entry: Entry = provider == .google ? .google : .microsoft
        if let status = mailboxProviderStatus(entry, receiving: receiving) {
            MailboxAccountProviderLabel(entry: entry, status: status)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("email-account-provider-" + provider.rawValue + "-status")
        } else {
            providerEntry(entry, choice: .direct(provider))
        }
    }
    private func finishAccount() {
        guard current else { return }
        if isAdding, let onCompletion { onCompletion(); return }
        if isAdding && showsEmailAddress {
            // Finish the inner native push before dismissing its owning add flow.
            // Ordinary Back leaves this flag false and retains the unsent fields.
            closesAfterEntry = true; showsEmailAddress = false
        } else { dismiss() }
    }
    private var accountForm: some View {
        Form {
            if current && !selectionMissing && !selectedAccountReadUnknown {
                if isAdding, directProvider != nil, displayedReceiving == nil, let connection = receiving?.connection {
                    Section {
                        Text(verbatim: connection.address)
                        Text(localized("One external receiving account is already connected. Manage that account before adding another."))
                            .foregroundStyle(.secondary).accessibilityIdentifier("email-provider-existing-connection")
                    }
                }
                if !accountDetailsVisible {
                    Section {
                        VStack(spacing: 16) {
                            Image(systemName: "envelope.fill")
                                .font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                            Text(localized("Add Account")).font(.largeTitle.bold())
                        }
                        .frame(maxWidth: .infinity).padding(.vertical)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                if accountDetailsVisible, let connection = displayedReceiving {
                    receivingStatus(connection)
                    if disconnectingReceiving {
                        Section {
                            Text(localized("Stop receiving from this account? Copied email stays in Basstok. Your original email is unchanged."))
                            Button(localized("Disconnect receiving"), role: .destructive) { disconnectReceiving(connection) }
                                .accessibilityIdentifier("email-import-disconnect-confirm")
                            Button(localized("Keep connected"), role: .cancel) { disconnectingReceiving = false }.accessibilityIdentifier("email-import-keep-connected")
                        }
                    }
                }
                Section {
                    if directProvider == nil {
                        if accountDetailsVisible {
                            accountField(localized("Email")) { accountAddressField }
                        } else { accountAddressField }
                    }
                    if directProvider == nil, accountDetailsVisible, receiving?.connection == nil {
                        Toggle(localized("Receive email"), isOn: $receives).accessibilityIdentifier("email-connect-receiving")
                    }
                    if accountDetailsVisible, let editingSender {
                        LabeledContent(localized("Sending"), value: localized(editingSender.canSend ? "Ready" : "Not ready"))
                            .accessibilityIdentifier("email-connect-sending-status")
                    } else if accountDetailsVisible, sending?.canManage == true,
                              directProvider == nil || receiving?.connection == nil {
                        Toggle(localized("Send email"), isOn: $sends).accessibilityIdentifier("email-smtp-consent")
                    }
                } header: {
                    if !accountDetailsVisible { Text(localized("Enter your email address")).textCase(nil) }
                } footer: {
                    // Explain the Basstok
                    // outcome in the selected workspace before any consent.
                    if isAdding, !accountDetailsVisible || (directProvider != nil && receiving?.connection == nil) {
                        Text(verbatim: additionPurpose)
                            .accessibilityIdentifier("email-add-purpose")
                    }
                    else if directProvider == nil, receiving?.connection == nil, sending?.canManage == true {
                        Text(localized("For sending only, turn off Receive email and turn on Send email."))
                    }
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(busy || receiving?.authorization != nil)
                if accountDetailsVisible && receives && receiving?.connection == nil { providerControls }
                if preparing { ProgressView().accessibilityLabel(localized("Checking account settings")) }
                if accountDetailsVisible, receives, receiving?.connection == nil, usesManualSettings,
                   let setup = receiving?.setup, setup.address == normalizedAddress {
                    Section {
                        accountField(localized("Host Name")) {
                            TextField(localized("Incoming mail server"), text: $host).accessibilityIdentifier("email-import-host")
                            .focused($focusedAccountField, equals: .incomingHost).submitLabel(.next)
                            .onSubmit { focusedAccountField = .incomingUsername }
                        }
                        accountField(localized("Username")) {
                            TextField(localized("Username"), text: $username).accessibilityIdentifier("email-import-username")
                            .focused($focusedAccountField, equals: .incomingUsername).submitLabel(.next)
                            .onSubmit { focusedAccountField = .incomingPassword }
                        }
                        accountField(localized("Password")) {
                            SecureField(localized("Required"), text: $password).accessibilityIdentifier("email-import-password")
                            .focused($focusedAccountField, equals: .incomingPassword).submitLabel(.done)
                            .onSubmit { focusedAccountField = nil }
                        }
                        DisclosureGroup(localized("Server options")) {
                            TextField(localized("Port"), value: $port, format: .number.grouping(.never)).keyboardType(.numberPad)
                        }
                        Text(verbatim: setup.method == .imap ? setup.instructions : manualInstructions)
                            .font(.footnote).foregroundStyle(.secondary)
                        if let help = setup.helpURL { Link(localized("Provider instructions"), destination: help) }
                    } header: {
                        Text(localized("Incoming Mail Server"))
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy || uncertainReceiving)
                    Section {
                        DisclosureGroup(localized("What gets copied")) {
                            Text(localized("Attachments and original files are copied. Basstok keeps checking for new email. Email files up to 10 MiB are supported, including attachments. Larger or unsupported email pauses copying; nothing is skipped."))
                                .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("email-import-scope")
                        }.accessibilityIdentifier("email-import-details")
                    } footer: {
                        Text(localized("Adding this account copies your supported email folders except Junk. Your original email stays unchanged."))
                    }
                }
                if accountDetailsVisible, sends, !usesBrowserAuthentication, let setup = smtpSetup, setup.address == normalizedAddress {
                    Section {
                        accountField(localized("Host Name")) {
                            TextField(localized("Outgoing mail server"), text: $smtp.host).accessibilityIdentifier("email-smtp-host")
                                .focused($focusedAccountField, equals: .outgoingHost).submitLabel(.next)
                                .onSubmit { focusedAccountField = .outgoingUsername }
                        }
                        accountField(localized("Username")) {
                            TextField(localized("Username"), text: $smtp.username).accessibilityIdentifier("email-smtp-username")
                                .focused($focusedAccountField, equals: .outgoingUsername).submitLabel(.next)
                                .onSubmit { focusedAccountField = .outgoingPassword }
                        }
                        accountField(localized("Password")) {
                            SecureField(localized("Required"), text: $smtp.password).accessibilityIdentifier("email-smtp-password")
                                .focused($focusedAccountField, equals: .outgoingPassword).submitLabel(.done)
                                .onSubmit { focusedAccountField = nil }
                        }
                        DisclosureGroup(localized("Server options")) {
                            accountField(localized("Port")) {
                                TextField(localized("Port"), text: $smtp.port).keyboardType(.numberPad).accessibilityIdentifier("email-smtp-port")
                            }
                            Picker(localized("Connection security"), selection: $smtp.security) {
                                Text("TLS").tag(SmtpSecurity.implicitTLS)
                                Text("STARTTLS").tag(SmtpSecurity.startTLS)
                            }.accessibilityIdentifier("email-smtp-security")
                        }
                        Text(setup.instructions).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("email-smtp-instructions")
                        if let help = setup.helpURL { Link(localized("Provider instructions"), destination: help) }
                    } header: {
                        Text(localized("Outgoing Mail Server"))
                    } footer: {
                        Text(localized("Saving checks the encrypted SMTP connection without sending an email."))
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy || uncertainSending)
                }
                connectionFailures
                if uncertainReceiving || uncertainSending || loadingFailure {
                    Button(localized("Refresh connections")) { load(refreshSetup: true) }.disabled(busy)
                        .accessibilityIdentifier("email-connect-refresh")
                }
                if let existing = editingSender, existing.method == .smtp {
                    Section {
                        if disconnectingSending {
                            Text(localized("Disconnect this sending address? Received email stays in Basstok."))
                            Button(localized("Disconnect sending address"), role: .destructive) { disconnectSending(existing) }
                                .accessibilityIdentifier("email-smtp-confirm-disconnect")
                            Button(localized("Cancel"), role: .cancel) { disconnectingSending = false }
                        } else {
                            Button(localized("Disconnect sending address"), role: .destructive) { disconnectingSending = true }
                                .disabled(busy || uncertainSending).accessibilityIdentifier("email-smtp-disconnect")
                        }
                    }
                }
                if isAdding && editingSender != nil {
                    Button(localized("Add Account")) { resetEntry() }.accessibilityIdentifier("email-smtp-add")
                }
                if isAdding && accountDetailsVisible && directProvider == nil { Section {
                    DisclosureGroup(isExpanded: $showsOtherOptions) {
                        if let mailbox { NavigationLink(localized("Connect Proton Mail")) { ProtonMailConnectView(mailbox: mailbox) }.accessibilityIdentifier("email-connector-proton") }
                    } label: { Text(localized("Other options")).accessibilityIdentifier("email-connector-options") }
                } }
            } else if selectionMissing {
                Text(localized("This account is no longer connected.")).foregroundStyle(.secondary)
            } else if busy { ProgressView() }
            else if loadingFailure {
                connectionFailures
                Button(localized("Refresh connections")) { load(refreshSetup: true) }.accessibilityIdentifier("email-connect-refresh")
            }
        }
        .navigationTitle(!accountDetailsVisible ? "" : directProvider?.title ?? localized(isAdding ? "New Account" : "Account"))
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if current && !selectionMissing && !selectedAccountReadUnknown && !accountDetailsVisible {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Next")) { showAccountDetails() }
                        .disabled(normalizedAddress == nil || busy).accessibilityIdentifier("email-account-next")
                }
            } else if canSave {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Save")) { connect() }
                        .disabled(!selectedReady || busy || preparing).accessibilityIdentifier("email-import-connect")
                }
            }
        }
        .task { load() }
        .onChange(of: address) { clearPasswords(); prepare() }
        .onChange(of: receives) { prepare() }
        .onChange(of: sends) { prepare() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { clearPasswords() } }
        .onChange(of: state.personalPresentationScope) { closeAfterAccessChange() }
        .onChange(of: state.sessionAuthorizationContextID) { closeAfterAccessChange() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { closeAfterAccessChange() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { closeAfterAccessChange() } }
        .onDisappear { clear() }
    }

    private func closeAfterAccessChange() {
        clear()
        if let onClose { onClose() } else { dismiss() }
    }

    private var isAdding: Bool { if case .connect = account { return true }; return false }
    private var accountAddressField: some View {
        TextField(localized("user@example.com"), text: $address)
            .keyboardType(.emailAddress).textContentType(.emailAddress)
            .disabled(!isAdding || editingSender != nil || busy)
            .focused($focusedAccountField, equals: .address)
            .onSubmit { if accountDetailsVisible { focusedAccountField = nil; prepare() } else { showAccountDetails() } }
            .submitLabel(.next)
            .accessibilityLabel(localized("Email address"))
            .accessibilityIdentifier("email-import-address")
    }
    @ViewBuilder private var providerControls: some View {
        if let authorization = receiving?.authorization {
            Section {
                Text(localized(authorization.stage == .exchanging
                    ? "Sign-in is not confirmed. Check the account before trying again." : "Finish signing in in your browser."))
                    .foregroundStyle(.secondary).accessibilityIdentifier("email-provider-status")
                if authorization.stage == .awaitingProvider {
                    Button(localized("Continue Sign-In")) { openProviderBrowser(authorization) }.disabled(browsing || busy)
                        .accessibilityIdentifier("email-provider-continue")
                }
                if !busy {
                    Button(localized("Check Sign-In")) { refreshProviderAuthorization() }.disabled(busy)
                        .accessibilityIdentifier("email-provider-refresh")
                    Button(localized("Cancel Sign-In"), role: .cancel) { cancelProviderAuthorization(authorization) }.disabled(busy)
                        .accessibilityIdentifier("email-provider-cancel")
                }
            }
        } else if let provider = directProvider {
            Section {
                if browserAvailable(provider) { providerButton(provider) }
                else {
                    Text(localized(provider == .google ? "Connecting Google email is not available here yet."
                        : "Connecting Microsoft email is not available here yet."))
                        .foregroundStyle(.secondary).accessibilityIdentifier("email-provider-unavailable")
                }
            } footer: {
                Text(localized(sends ? "Allow reading and sending email in your provider’s consent screen. Sending is optional. Your original account stays unchanged."
                    : "Allow reading email in your provider’s consent screen. Sending is not requested. Your original account stays unchanged."))
            }
        } else if let setup = receiving?.setup, setup.address == normalizedAddress {
            if selectedProvider != nil || setup.suggestedProvider != nil || browserAvailable(.google) || browserAvailable(.microsoft) {
                Section {
                    if let provider = selectedProvider {
                        if browserAvailable(provider) {
                            providerButton(provider)
                        } else {
                            Text(localized(provider == .google ? "Connecting Google email is not available here yet."
                                : "Connecting Microsoft email is not available here yet."))
                                .foregroundStyle(.secondary).accessibilityIdentifier("email-provider-unavailable")
                        }
                    }
                    Menu(localized(selectedProvider == nil ? "Choose Provider" : "Choose Another Provider")) {
                        if browserAvailable(.google) || setup.suggestedProvider == .google {
                            Button(MailboxOAuthProvider.google.accountTitle) { chooseProvider(.provider(.google)) }
                        }
                        if browserAvailable(.microsoft) || setup.suggestedProvider == .microsoft {
                            Button(MailboxOAuthProvider.microsoft.accountTitle) { chooseProvider(.provider(.microsoft)) }
                        }
                        Button(localized("Other Mail Account")) { chooseProvider(.other) }
                            .accessibilityIdentifier("email-provider-other")
                    }.disabled(busy || preparing).accessibilityIdentifier("email-provider-change")
                } footer: {
                    if let provider = selectedProvider,
                       browserAvailable(provider),
                       !setup.instructions.isEmpty { Text(verbatim: setup.instructions) }
                }
            }
        }
    }
    private var manualInstructions: String {
        localized("Enter your provider’s IMAP settings and an app password if available. Only encrypted connections are supported.")
    }
    private func acceptReceiving(_ value: MailboxReceiving) {
        guard current, let scope else { return }
        receiving = .init(canManage: value.canManage, connection: value.connection,
            setup: value.setup ?? state.personalPresentation.mailbox.mailboxAccounts(scope: scope)?.receiving?.setup,
            authorization: value.authorization, googleAvailable: value.googleAvailable, microsoftAvailable: value.microsoftAvailable)
    }
    private func acceptSending(_ value: EmailSending) {
        guard current else { return }
        sending = value
    }
    private func chooseProvider(_ choice: ProviderChoice) {
        providerChoice = choice; clearPasswords(); receivingFailure = nil; prepare()
    }
    private func providerButton(_ provider: MailboxOAuthProvider) -> some View {
        Button(localized("Sign In with {0}", provider.title)) { startProviderAuthorization(provider) }
            .disabled(busy || preparing || uncertainReceiving || (directProvider == nil && normalizedAddress == nil))
            .accessibilityIdentifier("email-provider-" + provider.rawValue)
    }
    private func startProviderAuthorization(_ provider: MailboxOAuthProvider) {
        guard current, let mailbox, receives, !busy, !uncertainReceiving, browserAvailable(provider),
              receiving?.canManage == true, receiving?.connection == nil,
              !sends || sending?.canManage == true && !uncertainSending,
              directProvider != nil || normalizedAddress != nil else { return }
        let address = requestedProviderAddress
        busy = true; receivingFailure = nil; clearPasswords()
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil } }
            do {
                let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox, action: .authorize(provider, address: address, sending: sends))
                guard operationGeneration == attempt, current, !Task.isCancelled, let authorization = result.authorization,
                      authorization.provider == provider, authorization.address == address, authorization.sending == sends else { return }
                acceptReceiving(result)
                openProviderBrowser(authorization)
            } catch { if operationGeneration == attempt, current, !Task.isCancelled {
                receivingFailure = localized("Couldn’t start sign-in. Check the account before trying again.")
            } }
        }
    }
    private func openProviderBrowser(_ authorization: MailboxAuthorization) {
        guard current, receiving?.authorization?.id == authorization.id, let url = authorization.authorizeURL,
              authorization.expiresAt > UInt64(Date().timeIntervalSince1970) else { return }
        do {
            browsing = true
            try providerBrowser.open(provider: url, destination: authorization.returnURL) { returned, cancelled in
                browsing = false
                guard current, receiving?.authorization?.id == authorization.id else { return }
                if cancelled { cancelProviderAuthorization(authorization) }
                else if let returned, authorization.acceptsReturn(returned) { refreshProviderAuthorization() }
                else { receivingFailure = localized("Sign-in could not be confirmed. Check Sign-In to read its current status.") }
            }
        } catch {
            browsing = false
            receivingFailure = localized("Couldn’t open sign-in. Try again or check its current status.")
        }
    }
    private func refreshProviderAuthorization() {
        guard current, let mailbox, !busy, let expected = receiving?.authorization else { return }
        busy = true
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil; prepare() } }
            do {
                let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox)
                guard operationGeneration == attempt, current, !Task.isCancelled else { return }
                guard let authorization = result.authorization, authorization.id == expected.id,
                      authorization.provider == expected.provider, authorization.address == expected.address,
                      authorization.sending == expected.sending else {
                    uncertainReceiving = true
                    receivingFailure = localized("Sign-in could not be confirmed. Refresh connections before trying again.")
                    return
                }
                acceptReceiving(result); receivingFailure = nil
                if authorization.stage == .ready {
                    await completeProviderAccount(authorization, attempt: attempt)
                }
            } catch { if operationGeneration == attempt, current, !Task.isCancelled {
                receivingFailure = localized("Couldn’t check sign-in. Try again.")
            } }
        }
    }
    private func cancelProviderAuthorization(_ authorization: MailboxAuthorization) {
        guard current, let mailbox, !busy else { return }
        providerBrowser.cancel(); browsing = false; busy = true
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil; prepare() } }
            do {
                let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox,
                    action: .cancelAuthorization(authorization.provider, authorization.id))
                guard operationGeneration == attempt, current, !Task.isCancelled else { return }
                acceptReceiving(result); receivingFailure = nil
            } catch { if operationGeneration == attempt, current, !Task.isCancelled {
                receivingFailure = localized("Cancellation wasn’t confirmed. Check Sign-In before trying again.")
            } }
        }
    }
    private func completeProviderAccount(_ authorization: MailboxAuthorization, attempt: UUID) async {
        guard current, let mailbox, operationGeneration == attempt, !Task.isCancelled,
              receiving?.authorization?.id == authorization.id, authorization.stage == .ready,
              authorization.provider == selectedProvider, authorization.address == requestedProviderAddress,
              authorization.sending == sends, receives, receiving?.canManage == true,
              !uncertainReceiving, receiving?.connection == nil,
              authorization.expiresAt > UInt64(Date().timeIntervalSince1970) else { return }
        providerBrowser.cancel(); browsing = false
        do {
            let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox,
                action: .completeAuthorization(authorization.provider, authorization.id))
            guard operationGeneration == attempt, current, !Task.isCancelled else { return }
            guard let connection = result.connection, authorization.address == nil || connection.address == authorization.address,
                  connection.method == (authorization.provider == .google ? .google : .microsoft) else {
                uncertainReceiving = true
                receivingFailure = localized("Connecting wasn’t confirmed. Refresh connections before trying again.")
                return
            }
            acceptReceiving(result); address = connection.address; receives = false; receivingFailure = nil
            let senders = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox)
            guard operationGeneration == attempt, current, !Task.isCancelled else { return }
            acceptSending(senders)
            if authorization.sending && !senders.senders.contains(where: {
                $0.connectionID == connection.connectionID && $0.address == connection.address && $0.canSend
            }) {
                sendingFailure = localized("Sending permission wasn’t granted. This account can receive email.")
            } else { finishAccount() }
        } catch { if operationGeneration == attempt, current, !Task.isCancelled {
            uncertainReceiving = true
            receivingFailure = localized("Connecting wasn’t confirmed. Refresh connections before trying again.")
        } }
    }
    private func showAccountDetails() {
        guard current, !busy, normalizedAddress != nil else { return }
        focusedAccountField = nil; showsAccountDetails = true; prepare()
    }
    @ViewBuilder private var connectionFailures: some View {
        if let failure = receivingFailure {
            Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("email-import-error")
        }
        if let failure = sendingFailure {
            Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("email-smtp-failure")
        }
    }
    private var displayedReceiving: MailboxReceiving.Connection? {
        guard let connection = receiving?.connection else { return nil }
        switch account {
        case .connect: return connection.address == normalizedAddress ? connection : nil
        case let .receiving(id, _): return connection.connectionID == id ? connection : nil
        case .sending: return nil
        }
    }

    private func accountField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            Text(title).frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 92, alignment: .leading)
            content().multilineTextAlignment(.leading)
        }
    }
    private func receivingStatus(_ connection: MailboxReceiving.Connection) -> some View {
        Section(localized("Receiving")) {
            Text(verbatim: connection.address).accessibilityIdentifier("email-import-account")
            if connection.state == .attention {
                Text(localized("Copying needs attention")).accessibilityIdentifier("email-import-attention")
            } else {
                switch connection.importState {
                case .importing:
                    HStack { ProgressView(); Text(localized("Copying your email…")) }.accessibilityIdentifier("email-import-progress")
                    Text(localized("You can close this screen. Copying continues on Basstok."))
                        .font(.footnote).foregroundStyle(.secondary)
                case .complete:
                    Text(localized("Email copying finished")).accessibilityIdentifier("email-import-complete")
                    Text(localized("Available email has been copied. Basstok will keep checking your connected email."))
                        .font(.footnote).foregroundStyle(.secondary)
                case .newMailOnly: Text(localized("Receiving new email"))
                }
            }
            if let detail = connection.detail, !detail.isEmpty {
                DisclosureGroup(localized("Details")) {
                    Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary)
                }.accessibilityIdentifier("email-import-connection-detail")
            }
            Button(localized(connection.method == .imap ? "Check for email" : "Refresh progress")) { check(connection) }
                .disabled(busy || uncertainReceiving).accessibilityIdentifier("email-import-check")
            Button(localized("Disconnect receiving"), role: .destructive) { disconnectingReceiving = true }
                .disabled(busy || uncertainReceiving).accessibilityIdentifier("email-import-disconnect")
        }
    }
    private func clearPasswords() { password = ""; smtp.password = "" }
    private func clear() {
        providerBrowser.cancel(); browsing = false
        generation = UUID(); operationGeneration = UUID()
        operation?.cancel(); operation = nil; preparation?.cancel(); preparation = nil
        busy = false; preparing = false; clearPasswords(); mailbox = nil; scope = nil
    }
    private func resetEntry() {
        generation = UUID(); preparation?.cancel(); preparation = nil; preparing = false
        editingSender = nil; smtp.clear(); smtpSetup = nil; address = ""; showsAccountDetails = false
        showsEmailAddress = false
        providerChoice = .automatic
        incomingDraftAddress = ""; host = ""; username = ""; clearPasswords(); receives = receiving?.connection == nil; sends = false
        disconnectingSending = false
    }
    private func load(refreshSetup: Bool = false) {
        guard !busy else { return }
        preparation?.cancel(); generation = UUID(); clearPasswords(); busy = true; loadingFailure = false
        // Read-only presentation survives a same-owner refresh. Each side still
        // needs its own current read before a management mutation can be submitted.
        let editedConnection = editingSender?.connectionID
        selectionMissing = false
        let expectedScope = state.personalPresentationScope, authorization = state.sessionAuthorizationContextID
        let revision = state.personalPresentation.mailbox.mailboxAccessRevision
        if let saved = state.personalPresentation.mailbox.mailboxAccounts(scope: expectedScope), saved.mailbox.owner == state.currentMemberIdentity {
            mailbox = saved.mailbox; scope = expectedScope; authorizationID = authorization; accessRevision = revision
            receiving = saved.receiving; sending = saved.sending
            if saved.sending?.setup?.address == normalizedAddress { smtpSetup = saved.sending?.setup }
        } else if !current {
            mailbox = nil; scope = nil; receiving = nil; sending = nil; smtpSetup = nil; editingSender = nil
        }
        receiving?.authorization = nil
        uncertainReceiving = true; uncertainSending = true
        switch account {
        case .connect: break
        case let .sending(id):
            if let sender = sending?.senders.first(where: { $0.connectionID == id && $0.method == .smtp }) {
                editingSender = sender; address = sender.address; receives = false; sends = true
            }
        case let .receiving(id, sendingID):
            if let connection = receiving?.connection, connection.connectionID == id {
                editingSender = sending?.senders.first { $0.connectionID == sendingID && $0.method != .basstok }
                address = connection.address; receives = false; sends = editingSender?.method == .smtp
            }
        }
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt {
                busy = false; operation = nil; prepare(refreshSetup: refreshSetup)
            } }
            do {
                let target = try await state.personalPresentation.mailbox.loadMailbox()
                guard operationGeneration == attempt, !Task.isCancelled, expectedScope == state.personalPresentationScope, authorization == state.sessionAuthorizationContextID,
                      revision == state.personalPresentation.mailbox.mailboxAccessRevision else { return }
                mailbox = target; scope = expectedScope; authorizationID = authorization; accessRevision = revision
                do { let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: target); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptReceiving(result); uncertainReceiving = false; receivingFailure = nil }
                catch { guard operationGeneration == attempt, current, !Task.isCancelled else { return }; loadingFailure = true; receivingFailure = localized("Couldn’t read receiving connections. Refresh to try again.") }
                guard operationGeneration == attempt, current, !Task.isCancelled else { return }
                do { let result = try await state.personalPresentation.mailbox.mailboxSending(mailbox: target); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptSending(result); uncertainSending = false; sendingFailure = nil
                    let selectedID: String?
                    switch account {
                    case .connect: selectedID = editedConnection
                    case let .sending(id): selectedID = id
                    case let .receiving(_, sendingID): selectedID = sendingID
                    }
                    editingSender = result.senders.first { $0.connectionID == selectedID && $0.method != .basstok }
                }
                catch { guard operationGeneration == attempt, current, !Task.isCancelled else { return }; loadingFailure = true; sendingFailure = localized("Couldn’t read sending addresses. Refresh to try again.") }
                guard operationGeneration == attempt, current, !Task.isCancelled else { return }
                switch account {
                case .connect:
                    if let authorization = receiving?.authorization {
                        address = authorization.address ?? ""
                        providerChoice = authorization.address == nil ? .direct(authorization.provider) : .provider(authorization.provider)
                        receives = true; sends = authorization.sending; showsAccountDetails = true
                        if entry == nil { showsEmailAddress = true }
                    }
                case .sending:
                    guard !uncertainSending, sending != nil else { return }
                    guard let sender = editingSender, sender.method == .smtp else { selectionMissing = true; return }
                    address = sender.address; receives = false; sends = true
                case let .receiving(id, _):
                    guard !uncertainReceiving, receiving != nil else { return }
                    guard let connection = receiving?.connection, connection.connectionID == id else { selectionMissing = true; return }
                    address = connection.address; receives = false; sends = editingSender?.method == .smtp
                }
                if receiving?.connection != nil { receives = false }
                prepare()
            } catch {
                if operationGeneration == attempt, !Task.isCancelled, expectedScope == state.personalPresentationScope,
                   authorization == state.sessionAuthorizationContextID, revision == state.personalPresentation.mailbox.mailboxAccessRevision {
                    loadingFailure = true
                }
            }
        }
    }
    private func prepare(refreshSetup: Bool = false) {
        generation = UUID(); preparation?.cancel(); preparing = false
        guard current, accountDetailsVisible, directProvider == nil, let mailbox, !busy, !selectionMissing, !selectedAccountReadUnknown, let value = normalizedAddress,
              editingSender == nil || editingSender?.method == .smtp else { return }
        if let setup = receiving?.setup, setup.address == value, incomingDraftAddress != setup.address {
            incomingDraftAddress = setup.address; host = setup.host; username = setup.username; port = setup.port
        }
        if sends, smtpSetup?.address != value,
           let setup = state.personalPresentation.mailbox.mailboxAccounts(scope: state.personalPresentationScope)?.sending?.setup,
           setup.address == value { smtpSetup = setup }
        if sends, let setup = smtpSetup, setup.address == value, smtp.address != value {
            smtp.prepare(setup, existing: editingSender?.smtp)
        }
        let expectedAddress = address, receive = receives, send = sends, existing = editingSender
        let attempt = UUID(); generation = attempt; preparing = true
        preparation = Task {
            defer { if generation == attempt { preparing = false } }
            do {
                try await Task.sleep(for: .milliseconds(350)); try Task.checkCancellation()
                if receive, receiving?.canManage == true, receiving?.connection == nil, refreshSetup || receiving?.setup?.address != value {
                  do {
                    let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox, action: .prepare(value))
                    guard generation == attempt, current, !Task.isCancelled, address == expectedAddress, receives == receive else { return }
                    acceptReceiving(result)
                    if let setup = result.setup, incomingDraftAddress != setup.address {
                        incomingDraftAddress = setup.address; host = setup.host; username = setup.username; port = setup.port
                    }
                  } catch is CancellationError { return } catch { if generation == attempt, current, !Task.isCancelled { loadingFailure = true } }
                }
                try Task.checkCancellation(); guard current, generation == attempt else { return }
                if send, !usesBrowserAuthentication, sending?.canManage == true, refreshSetup || smtpSetup?.address != value {
                    let result = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox, action: .prepare(value))
                    guard generation == attempt, current, !Task.isCancelled, address == expectedAddress, sends == send, let setup = result.setup else { return }
                    smtpSetup = setup
                    if smtp.address != setup.address { smtp.prepare(setup, existing: existing?.smtp) }
                }
            } catch is CancellationError {} catch { if generation == attempt, current, !Task.isCancelled, address == expectedAddress { loadingFailure = true } }
        }
    }
    private func connect() {
        guard current, let mailbox, !busy, selectedReady else { return }
        let incoming = receives ? incomingInput : nil
        let outgoing = sends ? smtp.configuration : nil
        let connectionID = editingSender?.connectionID ?? ""
        focusedAccountField = nil; clearPasswords(); preparation?.cancel(); busy = true
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil } }
            if let incoming {
                do { let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox, action: .connect(incoming)); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptReceiving(result); receives = false; receivingFailure = nil }
                catch { guard operationGeneration == attempt, current, !Task.isCancelled else { return }; uncertainReceiving = true; receivingFailure = localized("Receiving wasn’t confirmed. Refresh connections before trying again.") }
            }
            guard operationGeneration == attempt, current, !Task.isCancelled else { return }
            if let outgoing {
                do { let result = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox, action: .configure(outgoing, connectionID)); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptSending(result); sendingFailure = nil; editingSender = result.smtpSender(for: outgoing.endpoint.sender) }
                catch { guard operationGeneration == attempt, current, !Task.isCancelled else { return }; uncertainSending = true; sendingFailure = localized("Sending wasn’t confirmed. Refresh connections before trying again.") }
            }
            if embedded && !uncertainReceiving && !uncertainSending { finishAccount() }
        }
    }
    private func check(_ connection: MailboxReceiving.Connection) {
        guard current, let mailbox, !busy else { return }; busy = true
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil } }
            do { let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox, action: connection.method == .imap ? .check(connection.connectionID) : .load); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptReceiving(result); receivingFailure = nil }
            catch { if operationGeneration == attempt, current, !Task.isCancelled { receivingFailure = localized("Couldn’t check this account. Refresh connections before trying again."); uncertainReceiving = true } }
        }
    }
    private func disconnectReceiving(_ connection: MailboxReceiving.Connection) {
        guard current, let mailbox, !busy else { return }; busy = true; disconnectingReceiving = false
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil } }
            do { let result = try await state.personalPresentation.mailbox.mailboxReceiving(mailbox: mailbox, action: .disconnect(connection.connectionID)); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptReceiving(result); receives = true }
            catch { if operationGeneration == attempt, current, !Task.isCancelled { uncertainReceiving = true; receivingFailure = localized("Receiving changes weren’t confirmed. Refresh connections before trying again.") } }
        }
    }
    private func disconnectSending(_ sender: EmailSending.Sender) {
        guard current, let mailbox, !busy, sender.method == .smtp else { return }; busy = true; disconnectingSending = false
        let attempt = UUID(); operationGeneration = attempt
        operation = Task {
            defer { if operationGeneration == attempt { busy = false; operation = nil } }
            do { let result = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox, action: .disconnect(sender.connectionID)); guard operationGeneration == attempt, current, !Task.isCancelled else { return }; acceptSending(result); resetEntry() }
            catch { if operationGeneration == attempt, current, !Task.isCancelled { uncertainSending = true; sendingFailure = localized("Sending changes weren’t confirmed. Refresh connections before trying again.") } }
        }
    }
}

// One native Move Message sheet for Inbox selection and reader actions.
// Callers capture and validate the actual Email and authorization before filing.
struct MailboxMovePicker: View {
    let displays: [MailboxEmailDisplay]
    let ownerAccountID: String
    let onCancel: () -> Void
    let onMove: (EmailFolder) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if displays.count == 1, let display = displays.first {
                        MailboxEmailSummary(display: display, ownerAccountID: ownerAccountID)
                    } else {
                        HStack(spacing: 12) {
                            Image(systemName: "envelope.on.envelope").font(.title2)
                                .foregroundStyle(.secondary).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: displays.map(\.counterpart).joined(separator: ", "))
                                    .font(.headline).lineLimit(1)
                                Text(verbatim: localized("{0} messages", String(displays.count))).font(.subheadline)
                            }
                        }
                    }
                } header: { Text(localized("Move these messages to a new mailbox.")).textCase(nil) }
                Section {
                    ForEach([EmailFolder.inbox, .sent, .junk, .trash, .archive], id: \.self) { folder in
                        let alreadyFiled = displays.allSatisfy { $0.folder == folder }
                        Button { onMove(folder) } label: {
                            SwiftUI.Label {
                                Text(folder.title).foregroundStyle(alreadyFiled ? .secondary : .primary)
                            } icon: { Image(systemName: folder.symbol) }
                        }
                        .disabled(alreadyFiled)
                        .accessibilityIdentifier("email-move-destination-" + folder.rawValue)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle(localized("Move Message")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Cancel"), systemImage: "xmark", action: onCancel)
                        .labelStyle(.iconOnly).tint(.primary).accessibilityIdentifier("email-move-cancel")
                }
            }
        }
    }
}
