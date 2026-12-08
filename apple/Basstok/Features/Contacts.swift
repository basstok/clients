import Contacts
import ContactsUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import LinkPresentation
import Observation

// One explicit access/sync decision for
// Contacts and every recipient entry. iOS permission is not copy consent.
@MainActor @Observable
final class ContactsAccessPresentation {
    static let copyExplanation = "Sync names, phone numbers and email addresses by uploading a private copy to your Basstok account. Your iPhone contacts stay unchanged."
    private(set) var permission = CNContactStore.authorizationStatus(for: .contacts)
    private(set) var busy = false
    private(set) var failed = false
    private var generation = UUID()
    private var task: Task<Void, Never>?

    func refreshPermission() { permission = CNContactStore.authorizationStatus(for: .contacts) }

    func cancel() {
        generation = UUID(); task?.cancel(); task = nil; busy = false; failed = false
        refreshPermission()
    }

    func connect(state: AppState, context: PrivateContactPickerContext, completed: @escaping (Bool) -> Void) {
        guard !busy, state.privateContacts.isCurrentPrivateContactPicker(context) else { return }
        let attempt = UUID()
        generation = attempt; busy = true; failed = false
        task = Task {
            defer { if generation == attempt { busy = false; task = nil; refreshPermission() } }
            @MainActor func current() -> Bool {
                !Task.isCancelled && generation == attempt && state.privateContacts.isCurrentPrivateContactPicker(context)
            }
            do {
                if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
                    _ = try await CNContactStore().requestAccess(for: .contacts)
                }
                guard current() else { return }
                refreshPermission()
                guard selectedContactReadAllowed(permission) else { completed(false); return }
                let result = try await state.privateContacts.loadContacts(connectDeviceSource: true)
                guard current() else { return }
                failed = result.truncated || result.syncFailed
                guard !failed else { return }
                state.privateContacts.contactsChanged()
                completed(true)
            } catch {
                guard current() else { return }
                refreshPermission()
                if permission == .denied || permission == .restricted { completed(false) }
                else { failed = true }
            }
        }
    }
}

private struct ContactsSettingsExplanation: View {
    var explanation = "Contacts access is off. Choose Contacts in Settings to allow full or limited access. Syncing makes a private copy in your Basstok account."
    private var linkedExplanation: AttributedString {
        var text = AttributedString(explanation)
        if let range = text.range(of: "Settings") {
            text[range].link = URL(string: UIApplication.openSettingsURLString)
        }
        return text
    }
    var body: some View {
        Text(linkedExplanation)
            .accessibilityIdentifier("contacts-permission-explanation")
    }
}

// Settings' Contacts Access hierarchy, using native grouped rows. Apple's
// permission request and limited-access picker remain complete system screens.
struct ContactsAccessView: View {
    enum Result { case connected, individual, cancelled }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let model: ContactsAccessPresentation
    let context: PrivateContactPickerContext
    let recipient: Bool
    let connectImmediately: Bool
    let completed: (Result) -> Void
    @State private var showingLimitedAccess = false
    @State private var began = false

    private var current: Bool { state.privateContacts.isCurrentPrivateContactPicker(context) }
    private var accessTitle: String {
        switch model.permission {
        case .authorized: "Full Access"
        case .limited: "Limited Access"
        case .notDetermined: "Not Requested"
        case .denied: "None"
        case .restricted: "Restricted"
        @unknown default: "Unavailable"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Contacts Access", value: accessTitle)
                } footer: {
                    Text(ContactsAccessPresentation.copyExplanation)
                        .accessibilityIdentifier("contacts-access-copy-explanation")
                }
                Section {
                    switch model.permission {
                    case .notDetermined, .authorized:
                        Button(model.permission == .authorized ? "Sync Contacts" : "Connect Contacts", action: connect)
                            .accessibilityIdentifier("contacts-access-connect")
                    case .limited:
                        Button("Edit Selected Contacts") { showingLimitedAccess = true }
                            .accessibilityIdentifier("contacts-access-manage-selected")
                    case .denied:
                        EmptyView()
                    case .restricted:
                        Text("Access to contacts is restricted on this iPhone.")
                    @unknown default:
                        Text("Contacts access is unavailable.")
                    }
                    if model.busy { ProgressView("Syncing Contacts") }
                    if model.failed {
                        Text("Couldn’t sync contacts. Try again.").foregroundStyle(.secondary)
                        Button("Try Again", action: connect).accessibilityIdentifier("contacts-access-retry")
                    }
                } footer: {
                    ContactsSettingsExplanation(explanation: "Full Access shares your address book. Limited Access shares only the contacts you select. You can change access in Settings.")
                }
                .disabled(model.busy || !current)
                if recipient {
                    Section {
                        Button("Choose a Contact") { completed(.individual) }
                            .accessibilityIdentifier("contacts-access-choose-one")
                    } footer: {
                        Text("Use your Basstok contacts, or choose one iPhone contact to copy privately without syncing your address book.")
                    }
                    .disabled(model.busy || !current)
                }
            }
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { completed(.cancelled) }
            } }
            .accessibilityIdentifier("contacts-access-form")
            .contactAccessPicker(isPresented: $showingLimitedAccess) { _ in
                guard current else { return }
                connect()
            }
        }
        .task {
            guard !began else { return }
            began = true
            if connectImmediately {
                if model.permission == .limited { showingLimitedAccess = true }
                else { connect() }
            }
        }
        .onChange(of: state.personalPresentationScope) { retireIfNeeded() }
        .onChange(of: state.sessionAuthorizationContextID) { retireIfNeeded() }
        .onChange(of: state.selectedTab) { retireIfNeeded() }
        .onChange(of: state.privateContacts.canSave) { retireIfNeeded() }
        .onChange(of: scenePhase) { _, phase in
            model.refreshPermission()
            // Returning from Settings only refreshes the access status. Sync
            // still needs the person's explicit action in this workspace.
            if phase == .background { model.cancel(); showingLimitedAccess = false }
        }
        .onDisappear { model.cancel() }
    }

    private func connect() {
        guard current else { return }
        model.connect(state: state, context: context) { connected in
            if connected { completed(.connected) }
            else if !recipient { completed(.cancelled) }
        }
    }
    private func retireIfNeeded() {
        if !current { model.cancel(); showingLimitedAccess = false; completed(.cancelled) }
    }
}

enum ContactsList: Hashable {
    case all, saved, phone, email, messages, textMessages, fax, archive
    case custom(PrivateContactList)
    static let automatic: [Self] = [.all, .saved, .phone, .email, .messages, .textMessages, .fax]
    var title: String {
        switch self {
        case .all: "Contacts"
        case .saved: "Saved Contacts"
        case .phone: "Phone"
        case .email: "Email"
        case .messages: "Messages"
        case .textMessages: "Text Messages"
        case .fax: "Fax"
        case .archive: "Archive"
        case .custom(let list): list.name
        }
    }
    var symbol: String {
        switch self {
        case .all: "person.crop.circle"
        case .saved: "person.crop.rectangle.stack"
        case .phone: "phone"
        case .email: "envelope"
        case .messages: "bubble.left.and.bubble.right"
        case .textMessages: "phone.bubble"
        case .fax: "printer"
        case .archive: "archivebox"
        case .custom: "person.2"
        }
    }
    var filter: ContactDirectoryList {
        switch self {
        case .all, .archive, .custom: .all
        case .saved: .saved
        case .phone: .phone
        case .email: .email
        case .messages: .messages
        case .textMessages: .textMessages
        case .fax: .fax
        }
    }
    var custom: PrivateContactList? { if case .custom(let value) = self { value } else { nil } }
    var key: String {
        switch self {
        case .all: "all"
        case .saved: "saved"
        case .phone: "phone"
        case .email: "email"
        case .messages: "messages"
        case .textMessages: "text_messages"
        case .fax: "fax"
        case .archive: "archive"
        case .custom(let list): list.id
        }
    }
}



enum AccountNavigationDestination: Hashable {
    enum Settings: Hashable {
        case profile, privacy, about, pendingRecordings
        case mailboxProvider(MailboxImportView.Entry)
        case addBasstok, addXenForo
        case importedConversations, savedContributions
    }
    case directory(ContactsList)
    case lists
    case settings(Settings)
}

struct ContactsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var width
    @Binding var path: [AccountNavigationDestination]
    @State private var directory = PrivateContactsPresentation()

    private var defaultSection: AccountNavigationDestination {
        .settings(state.isAuthenticated && state.member != nil ? .profile : .about)
    }


    // The first route selects a sidebar row. Deeper routes stay in its detail
    // stack as iPadOS expands and collapses the columns.
    private var sectionSelection: Binding<AccountNavigationDestination?> {
        Binding(
            get: { path.first ?? (width == .regular ? defaultSection : nil) },
            set: { selection in
                if let selection {
                    if path.first != selection { path = [selection] }
                } else if width != .regular {
                    path = []
                }
            }
        )
    }

    private var columns: some View {
        NavigationSplitView(preferredCompactColumn: Binding(
            get: { path.isEmpty ? .sidebar : .detail },
            set: { if $0 == .sidebar && width != .regular && !path.isEmpty { path = [] } }
        )) {
            accountRoot(selection: sectionSelection)
                .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 400)
        } detail: {
            let section = path.first ?? defaultSection
            NavigationStack(path: Binding(
                get: { Array(path.dropFirst()) },
                set: { if path.first == section { path = [section] + $0 } }
            )) {
                screen(section, close: {
                    if path.first == section { path = [] }
                })
                .navigationDestination(for: AccountNavigationDestination.self) { screen($0) }
            }
            .id(section)
        }
        .navigationSplitViewStyle(.balanced)
    }

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                columns.id(state.contactsNavigationRevision)
            } else {
                NavigationStack(path: $path) {
                    accountRoot()
                        .navigationDestination(for: AccountNavigationDestination.self) { screen($0) }
                }
            }
        }
        .toolbarBackgroundVisibility(.visible, for: .tabBar)
        // Same-owner presentation refreshes (including an uploaded avatar)
        // invalidate reads, not the person's current navigation workspace.
        .onChange(of: state.personalPresentationScope.read) { path = []; directory.clear() }
        .onChange(of: state.privateContacts.canRead) { _, allowed in
            if !allowed { path = []; directory.clear() }
        }
    }

    private func accountRoot(selection: Binding<AccountNavigationDestination?>? = nil) -> some View {
        AccountView(originatingTab: .contacts, presentedAsSheet: false, contactsRoot: true, selection: selection)
    }

    @ViewBuilder private func screen(_ destination: AccountNavigationDestination, close: (() -> Void)? = nil) -> some View {
        switch destination {
        case .directory(let list):
            ContactsDirectoryView(list: list, model: directory, showsLists: !path.contains(.lists))
        case .lists:
            ContactsListsView(path: $path)
        case .settings(let settings):
            AccountSettingsDestinationView(destination: settings, originatingTab: .contacts, close: close)
        }
    }
}

private struct ContactsListsView: View {
    @Environment(AppState.self) private var state
    @Binding var path: [AccountNavigationDestination]
    @State private var lists = PrivateContactListsPresentation()
    @State private var editMode: EditMode = .inactive
    @State private var adding = false
    @State private var renaming: PrivateContactList?
    @State private var deleting: PrivateContactList?
    @State private var name = ""
    @FocusState private var nameFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    private var editingName: Bool { adding || renaming != nil }
    private var sortedLists: [PrivateContactList] { lists.items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private func listLabel(_ list: ContactsList) -> some View {
        SwiftUI.Label {
            Text(list.title).foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: list.symbol).foregroundStyle(.tint)
        }
    }
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope; let active: Bool; let revision: UInt64
    }
    private var readIdentity: ReadIdentity {
        .init(scope: state.personalPresentationScope, active: state.privateContacts.canRead && state.selectedTab == .contacts && scenePhase != .background,
            revision: state.privateContacts.revision)
    }

    var body: some View {
        List {
            Section {
                ForEach(ContactsList.automatic, id: \.self) { list in
                    NavigationLink(value: AccountNavigationDestination.directory(list)) {
                        listLabel(list)
                    }
                    .selectionDisabled()
                    .listRowBackground(Color(uiColor: .systemBackground))
                    .id(list).accessibilityIdentifier("contacts-list-" + list.key)
                }
            }
            if !sortedLists.isEmpty || adding {
                Section {
                    ForEach(sortedLists) { list in
                        if renaming?.id == list.id { nameField }
                        else {
                            NavigationLink(value: AccountNavigationDestination.directory(.custom(list))) {
                                listLabel(.custom(list))
                            }
                            .selectionDisabled()
                            .listRowBackground(Color(uiColor: .systemBackground))
                            .accessibilityIdentifier("contacts-custom-list-" + list.id)
                            .contextMenu {
                                Button("Rename", systemImage: "pencil") { rename(list) }
                                Button("Delete List", systemImage: "trash", role: .destructive) { deleting = list }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("Delete", systemImage: "trash", role: .destructive) { deleting = list }
                                Button("Rename", systemImage: "pencil") { rename(list) }
                            }
                        }
                    }
                    .onDelete { offsets in if let index = offsets.first { deleting = sortedLists[index] } }
                    if adding { nameField }
                }
            }
            if lists.failed {
                Section {
                    Text("Couldn’t update Lists.").foregroundStyle(.secondary)
                    Button("Try Again") { Task { await lists.load(state: state) } }
                }
            }
            if lists.nextCursor != nil {
                Button("More Lists") { Task { await lists.load(state: state, more: true) } }.disabled(lists.busy)
            }
            if lists.discardedEarlier {
                Button("Back to start") { Task { await lists.load(state: state) } }.disabled(lists.busy)
            }
            Section {
                NavigationLink(value: AccountNavigationDestination.directory(.archive)) {
                    listLabel(.archive)
                }
                .selectionDisabled()
                .listRowBackground(Color(uiColor: .systemBackground))
                .accessibilityIdentifier("contacts-hidden")
            }
        }
        .resetParentListScroll()
        .listStyle(.plain)
        .navigationTitle("Lists")
        .navigationBarTitleDisplayMode(.large)
        .environment(\.editMode, $editMode)
        .disabled(lists.busy && editingName)
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                if editingName { Button("Cancel") { finishEditing() }.disabled(lists.busy) }
                else if !lists.items.isEmpty { EditButton() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if editingName {
                    if lists.busy { ProgressView() }
                    else {
                        Button("Done") { Task { await save() } }.disabled(!PrivateContactList.validName(trimmedName))
                            .accessibilityIdentifier("contacts-list-save")
                    }
                } else if !editMode.isEditing {
                    Button("Add List") { editMode = .inactive; adding = true; name = ""; nameFocused = true }
                        .disabled(!lists.loaded || lists.busy || !state.privateContacts.canRead)
                        .accessibilityIdentifier("contacts-add-list")
                }
            }
        }
        .confirmationDialog("Delete List?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { list in
            Button("Delete List", role: .destructive) { Task { _ = await lists.remove(list, state: state) } }
        } message: { _ in Text("The contacts in this list will remain in Contacts.") }
        .refreshable { await lists.load(state: state) }
        .task(id: readIdentity) { if readIdentity.active { await lists.load(state: state) } else if !state.privateContacts.canRead { lists.clear() } }
        .onChange(of: state.personalPresentationScope) { finishEditing(); deleting = nil; lists.clear() }
        .onChange(of: state.privateContacts.canRead) { _, allowed in
            if !allowed { finishEditing(); deleting = nil; lists.clear() }
        }
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameField: some View {
        HStack {
            Image(systemName: "person.2").foregroundStyle(.tint)
            TextField("List Name", text: $name).focused($nameFocused).submitLabel(.done)
                .accessibilityIdentifier("contacts-list-name").onSubmit { Task { await save() } }
        }
    }
    private func rename(_ list: PrivateContactList) {
        editMode = .inactive; adding = false; renaming = list; name = list.name; nameFocused = true
    }
    private func finishEditing() { adding = false; renaming = nil; name = ""; nameFocused = false }
    private func save() async {
        guard PrivateContactList.validName(trimmedName) else { return }
        let wasAdding = adding
        if let result = await lists.save(name: trimmedName, id: renaming?.id, state: state) {
            finishEditing()
            if wasAdding { path.append(.directory(.custom(result))) }
        }
    }
}


private struct ContactsDirectoryView: View {
    let list: ContactsList
    let showsLists: Bool
    init(list: ContactsList, model: PrivateContactsPresentation, showsLists: Bool) {
        self.list = list
        self.model = model
        self.showsLists = showsLists
        _sort = State(initialValue: list.custom == nil ? .recent : .name)
    }
    private var hidden: Bool { list == .archive }
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let active: Bool
        let query: String
        let sort: ContactDirectorySort
        let list: ContactsList
        let contactsRevision: UInt64
    }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let model: PrivateContactsPresentation
    @State private var search = ""
    @State private var searchPresented = false
    @State private var sort: ContactDirectorySort = .recent
    @State private var selected: ContactTarget?
    @State private var chat: ChatDestination?
    @State private var contactAccess = ContactsAccessPresentation()
    @State private var contactSaving = PrivateContactPickerPresentation()
    @State private var importGeneration = UUID()
    @State private var importFailed = false
    @State private var listOverflows = false
    @State private var addingContacts = false
    @State private var listMutationBusy = false
    @State private var listMutationFailed = false

    private var items: [ContactDirectoryEntry] { model.items(in: state) }
    private var importing: Bool { contactAccess.busy }
    private var contactPermission: CNAuthorizationStatus { contactAccess.permission }
    private var filingAction: NativeFilingPresentation { hidden ? .returnTo(localized("Contacts")) : .archive }
    private var showsMyCard: Bool { list == .all && search.isEmpty && state.privateContacts.canRead }
    private var showsSearchContactAccess: Bool {
        (list == .all || list == .saved) && state.privateContacts.canRead && !search.isEmpty && contactPermission == .limited
    }
    private var contactAccessExplanation: String {
        ContactsAccessPresentation.copyExplanation
    }
    private var hasOverflowingContacts: Bool {
        (!items.isEmpty && listOverflows) || model.nextCursor != nil || model.discardedEarlier
    }
    private var showsActions: Bool {
        model.loaded && hasOverflowingContacts
    }
    private var readIdentity: ReadIdentity {
        .init(scope: state.personalPresentationScope,
            active: scenePhase != .background && state.privateContacts.canRead && state.selectedTab == .contacts, query: search, sort: sort, list: list,
            contactsRevision: state.privateContacts.revision)
    }


    var body: some View {
        Group {
            List {
                if showsMyCard { Section { MyCardNavigationRow() } }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { contact in
                            Button { selected = contact.target } label: {
                                PrivateContactDirectoryRow(contact: contact, chevron: true, available: { readIdentity.active })
                            }
                            .accessibilityIdentifier("private-contact-" + contact.target.key)
                            .swipeActions(edge: .trailing, allowsFullSwipe: list.custom == nil) {
                                Button(filingAction.title, systemImage: filingAction.symbol) {
                                    Task { await model.setHidden(!hidden, entry: contact, state: state) }
                                }
                                .labelStyle(.titleAndIcon).tint(filingAction.tint).disabled(model.busy)
                                .accessibilityIdentifier("contact-swipe-archive")
                                if let custom = list.custom {
                                    Button("Remove from List", systemImage: "person.badge.minus", role: .destructive) {
                                        Task { await remove(contact.target, from: custom) }
                                    }.disabled(listMutationBusy).accessibilityIdentifier("contact-remove-from-list")
                                }
                            }
                            .contextMenu {
                                if let custom = list.custom {
                                    Button("Remove from List", systemImage: "person.badge.minus", role: .destructive) {
                                        Task { await remove(contact.target, from: custom) }
                                    }.disabled(listMutationBusy)
                                }
                            }
                        }
                    }
                }
                if model.failed && (model.loaded || model.nextCursor != nil) {
                    Text(model.restartRequired ? "Contacts changed. Refresh to continue." : "Couldn’t load contacts.").font(.footnote).foregroundStyle(.secondary)
                    retry
                }
                if model.mutationFailed {
                    Text("Couldn’t archive or restore this contact. Try again.")
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("contacts-archive-error")
                }
                if listMutationFailed { Text("Couldn’t remove the contact from this list. Try again.").foregroundStyle(.secondary) }
                if model.nextCursor != nil {
                    if items.isEmpty { Text("Continue looking for contacts.").foregroundStyle(.secondary) }
                    Button("Load more") { Task { await load(more: true) } }
                        .disabled(model.busy).accessibilityIdentifier("contacts-load-more")
                }
                if model.discardedEarlier {
                    Button("Back to start") { Task { await load() } }
                        .disabled(model.busy).accessibilityIdentifier("contacts-first")
                }
                if showsMyCard, items.isEmpty, model.nextCursor == nil {
                    emptyState
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                if list == .all || list == .saved, state.privateContacts.canRead, search.isEmpty, !items.isEmpty {
                    contactAccessSection
                } else if showsSearchContactAccess {
                    contactSearchAccessSection
                }
            }
            .listStyle(.plain)
            .overlay {
                if !showsMyCard, !showsSearchContactAccess, items.isEmpty, model.nextCursor == nil {
                    emptyState
                }
            }
            .navigationTitle(list.title)
            .navigationBarTitleDisplayMode(.large)
            .scrollBounceBehavior(.always, axes: .vertical)
            .pullDownSearch(text: Binding(get: { search }, set: { value in
                guard value != search, value.utf8.count <= 256 else { return }
                search = value; selected = nil; model.clear()
            }), isPresented: $searchPresented, minimizesWhenInactive: true,
                onOverflowChange: { listOverflows = $0 })
            .toolbar {
                if showsLists {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink(value: AccountNavigationDestination.lists) { Text(localized("Lists")) }
                            .accessibilityIdentifier("contacts-lists")
                    }
                }
                if list.custom != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Add Contacts", systemImage: "person.badge.plus") { addingContacts = true }
                            .disabled(!readIdentity.active || listMutationBusy).accessibilityIdentifier("contacts-list-add-contacts")
                    }
                }
                if showsActions {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Picker("Sort", selection: $sort) {
                                ForEach(ContactDirectorySort.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.accessibilityIdentifier("contacts-sort")
                        } label: { MoreActionsLabel(title: localized("Contacts actions")) }
                        .accessibilityIdentifier("contacts-actions")
                    }
                }
            }
            .sheet(isPresented: $addingContacts, onDismiss: { Task { await load(refresh: true, explicitlyRequested: false) } }) {
                if let custom = list.custom { PrivateContactListPicker(list: custom, scope: state.personalPresentationScope) }
            }
            .alert(localized("Couldn’t connect contacts"), isPresented: $importFailed) {
                Button(localized("OK"), role: .cancel) {}
            } message: { Text(localized("Some contacts couldn’t be synced. Try again.")) }
            .refreshable { await load() }
            .navigationDestination(item: $selected) { target in
                PrivateContactCard(target: target, scope: state.personalPresentationScope, originatingTab: .contacts, hidden: hidden,
                    entry: { model.items(in: state).first { $0.target == target } }, isBusy: { model.busy },
                    mutationFailed: { model.mutationFailed }, setHidden: { entry in
                        if await model.setHidden(!hidden, entry: entry, state: state) { selected = nil }
                    }, selection: { model.selection(for: target, state: state) }, saved: { model.saved($0, state: state) }) { locator in
                    selected = nil; chat = .init(chatID: locator, messageID: nil)
                }
            }
            .navigationDestination(item: $chat) { ChatDetailView(destination: $0) }
        }
        .task(id: readIdentity) {
            if readIdentity.active {
                contactAccess.refreshPermission()
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                if !Task.isCancelled { await load(refresh: true, explicitlyRequested: false) }
            }
            else if !state.privateContacts.canRead { clear() }
            else { suspend() }
        }
        .onChange(of: state.selectedTab) { _, tab in
            if tab != .contacts { searchPresented = false; suspend() }
        }
        .onChange(of: state.personalPresentationScope) {
            clear()
            // The new identity task may already have begun before this cleanup.
            // Ensure the current foreground scope still gets its ordinary read.
            Task { await load(explicitlyRequested: false) }
        }
        .onChange(of: state.privateContacts.canRead) { _, allowed in if !allowed { clear() } }
        .onChange(of: state.contactsNavigationRevision) {
            guard state.selectedTab == .contacts else { return }
            // Restore default entry without animating a previously active
            // search field closed, including on iOS 18.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { selected = nil; chat = nil; search = ""; searchPresented = false }
        }
        .onChange(of: items) { _, current in
            if let selected, !current.contains(where: { $0.target == selected }) { self.selected = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            contactAccess.refreshPermission()
            if phase == .active, readIdentity.active { Task { await load(explicitlyRequested: false) } }
            else if phase == .background { suspend() }
        }
        .onDisappear { suspend() }
        .onChange(of: contactAccess.failed) { _, failed in importFailed = failed }
    }

    @ViewBuilder private var contactAccessSection: some View {
        switch contactPermission {
        case .denied:
            Section {} footer: { ContactsSettingsExplanation() }
        case .restricted:
            Section {
                Text("This iPhone doesn’t allow access to contacts. You can still choose an individual contact when calling or sending a message.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .notDetermined:
            if !items.isEmpty {
                Section {
                    accessButton("Connect Contacts", identifier: "contacts-import-footer")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .buttonStyle(.borderless).foregroundStyle(.tint)
                        .listRowSeparator(.hidden)
                        .disabled(importing)
                } footer: {
                    Text(contactAccessExplanation).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("contacts-permission-context")
                }
            }
        case .limited, .authorized:
            Section {
                accessButton(contactPermission == .limited ? "Manage Contacts" : "Connect Contacts", identifier: "contacts-import")
                    .buttonStyle(.borderless).foregroundStyle(.tint)
                    .listRowSeparator(.hidden)
                    .disabled(importing)
            } header: {
                Text(contactPermission == .limited ? "Limited Access to Contacts" : "iPhone Contacts")
            } footer: {
                Text(contactAccessExplanation).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("contacts-permission-context")
            }
        @unknown default:
            EmptyView()
        }
    }

    // Apple's protected search control owns undisclosed contact matches and the
    // grant. Only its deliberate approval connects the permitted private copy.
    private var contactSearchAccessSection: some View {
        let scope = state.personalPresentationScope
        let generation = importGeneration
        return Section {
            ContactAccessButton(queryString: search) { identifiers in
                guard !identifiers.isEmpty, scope == state.personalPresentationScope,
                      generation == importGeneration, readIdentity.active else { return }
                connectAllowedContacts()
            }
            .font(.body).foregroundStyle(.primary)
            .disabled(importing).accessibilityIdentifier("contacts-search-access")
        } header: {
            Text("iPhone Contacts")
        } footer: {
            Text(contactAccessExplanation).font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.busy && !model.loaded { ProgressView().accessibilityIdentifier("contacts-loading") }
        else if model.failed && !model.loaded || !state.privateContacts.canRead {
            ContentUnavailableView {
                SwiftUI.Label(localized("Contacts unavailable"), systemImage: "person.crop.circle.badge.exclamationmark")
            } actions: { retry }
        } else if model.loaded {
            if !search.isEmpty { ContentUnavailableView.search(text: search) }
            else if hidden {
                ContentUnavailableView("No archived contacts", systemImage: "person.crop.circle")
                    .accessibilityIdentifier("contacts-empty")
            } else if list != .all && list != .saved {
                ContentUnavailableView("No contacts in this list", systemImage: list.symbol)
                    .accessibilityIdentifier("contacts-empty")
            } else {
                ContentUnavailableView {
                    SwiftUI.Label(localized(contactPermission == .denied ? "Allow Access to Contacts" :
                        contactPermission == .restricted ? "Contacts Access Restricted" :
                        showsMyCard ? "No other contacts yet" : "No contacts yet"), systemImage: "person.crop.rectangle.stack")
                } description: {
                    if contactPermission == .denied {
                        ContactsSettingsExplanation()
                    } else if contactPermission == .restricted {
                        Text("Access to contacts is restricted on this iPhone. You can still choose one contact when calling or sending a message.")
                    } else {
                        Text(contactAccessExplanation).accessibilityIdentifier("contacts-permission-context")
                    }
                } actions: {
                    if contactPermission != .restricted && contactPermission != .denied {
                        accessButton(contactPermission == .limited ? "Manage Contacts" : "Connect Contacts",
                            identifier: "empty-collection-create", prominent: true)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("contacts-empty")
            }
        }
    }

    private var retry: some View {
        Button(model.restartRequired ? "Refresh" : localized("Try again")) { Task { await load(more: !model.restartRequired && model.nextCursor != nil, refresh: model.restartRequired) } }
            .disabled(model.busy)
            .accessibilityIdentifier("contacts-retry")
    }

    private func accessButton(_ title: String, identifier: String, prominent: Bool = false) -> some View {
        RecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
            enabled: readIdentity.active && !importing, title: title, accessOnly: true, prominent: prominent,
            identifier: identifier, prepare: {}) { _ in
                contactAccess.refreshPermission()
                Task { await load(refresh: true, explicitlyRequested: false) }
            }
    }

    private func load(more: Bool = false, refresh: Bool = false, explicitlyRequested: Bool = true) async {
        guard readIdentity.active else { return }
        await model.load(state: state, query: search, hidden: hidden, sort: sort, list: list.filter, customList: list.custom?.id, more: more, restarting: refresh,
            explicitlyRequested: explicitlyRequested)
    }

    private func clear() {
        suspend()
        selected = nil; chat = nil; search = ""; listOverflows = false; addingContacts = false; listMutationFailed = false; model.clear()
    }

    private func remove(_ target: ContactTarget, from list: PrivateContactList) async {
        guard readIdentity.active, !listMutationBusy else { return }
        let scope = state.personalPresentationScope
        listMutationBusy = true; listMutationFailed = false
        defer { listMutationBusy = false }
        do {
            let page = try await state.privateContacts.privateContactLists()
            guard readIdentity.active, scope == state.personalPresentationScope else { return }
            _ = try await state.privateContacts.setPrivateContactListMembership(id: list.id, target: target, included: false, revision: page.revision)
            guard readIdentity.active, scope == state.personalPresentationScope else { return }
            await load(refresh: true)
        } catch { if scope == state.personalPresentationScope { listMutationFailed = true } }
    }

    private func suspend() {
        model.suspendReads()
        importGeneration = UUID()
        contactAccess.cancel(); contactSaving.clear(); importFailed = false
    }

    private func connectAllowedContacts() {
        guard readIdentity.active, let context = state.privateContacts.capturePrivateContactPicker() else { return }
        contactAccess.connect(state: state, context: context) { _ in
            Task { await load(refresh: true, explicitlyRequested: false) }
        }
    }
}

// One row for directory browsing and deliberate list selection.
struct PrivateContactDirectoryRow: View {
    @Environment(AppState.self) private var state
    let contact: ContactDirectoryEntry
    var chevron = false
    let available: () -> Bool
    private var title: String {
        guard available(), case .phone(let number) = contact.target,
              let reference = contact.name.source.savedReference,
              let details = state.privateContacts.cachedSavedPrivateContact(reference)?.contact.details else { return contact.title }
        return details.displayName ?? number
    }

    var body: some View {
        HStack {
            SavedContactAvatar(name: title, target: contact.avatarTarget, size: AvatarLayout.listSize, available: available)
            VStack(alignment: .leading) {
                Text(verbatim: title).foregroundStyle(Color.primary)
                if let value = contact.target.value, value != title {
                    Text(verbatim: value).font(.subheadline).foregroundStyle(Color.secondary).lineLimit(1)
                }
                if !contact.reasonText.isEmpty { Text(verbatim: contact.reasonText).font(.caption).foregroundStyle(Color.secondary) }
            }
            Spacer()
            if chevron { Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color(.tertiaryLabel)) }
        }
    }
}

private struct PrivateContactListPicker: View {
    let list: PrivateContactList
    let scope: PersonalPresentation.Scope
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var model = PrivateContactsPresentation()
    @State private var search = ""
    @State private var selected: Set<ContactTarget> = []
    @State private var saving = false
    @State private var failed = false
    private var current: Bool { scope == state.personalPresentationScope && state.privateContacts.canRead && state.selectedTab == .contacts }
    var body: some View {
        NavigationStack {
            List {
                ForEach(model.items(in: state)) { contact in
                    Button {
                        if selected.contains(contact.target) { selected.remove(contact.target) }
                        else if selected.count < PrivateContactsPresentation.windowSize { selected.insert(contact.target) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(contact.target) ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint)
                            PrivateContactDirectoryRow(contact: contact, available: { current })
                        }
                    }
                    .accessibilityIdentifier("contacts-list-pick-" + contact.target.key)
                    .accessibilityAddTraits(selected.contains(contact.target) ? .isSelected : [])
                }
                if model.busy && !model.loaded { ProgressView() }
                if model.failed || failed {
                    Text(failed ? "Couldn’t add the selected contacts. Confirmed additions have been kept." : "Couldn’t load contacts.")
                        .foregroundStyle(.secondary)
                    Button("Try Again") { Task { if failed { await save() } else { await load() } } }
                }
                if model.nextCursor != nil { Button("More Contacts") { Task { await load(more: true) } }.disabled(model.busy) }
                if model.discardedEarlier { Button("Back to start") { Task { await load() } }.disabled(model.busy) }
                if model.loaded && model.items(in: state).isEmpty && model.nextCursor == nil {
                    ContentUnavailableView.search(text: search)
                }
            }
            .disabled(saving)
            .navigationTitle("Add Contacts").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() }
                    else { Button("Done") { Task { await save() } }.disabled(selected.isEmpty || !current).accessibilityIdentifier("contacts-list-add-done") }
                }
            }
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                if !Task.isCancelled { await load() }
            }
            .refreshable { await load() }
        }
        .interactiveDismissDisabled(saving)
        .onChange(of: state.personalPresentationScope) { model.clear(); selected = []; dismiss() }
        .onChange(of: state.privateContacts.canRead) { _, allowed in if !allowed { model.clear(); selected = []; dismiss() } }
        .onChange(of: state.selectedTab) { _, tab in if tab != .contacts { model.clear(); selected = []; dismiss() } }
    }
    private func load(more: Bool = false) async {
        guard current, !saving, search.utf8.count <= 256 else { return }
        await model.load(state: state, query: search, sort: .name, more: more, restarting: !more)
    }
    private func save() async {
        guard current, !saving, !selected.isEmpty else { return }
        saving = true; failed = false
        defer { saving = false }
        do {
            var revision = try await state.privateContacts.privateContactLists().revision
            for target in selected.sorted(by: { $0.key < $1.key }) {
                guard current else { return }
                let result = try await state.privateContacts.setPrivateContactListMembership(id: list.id, target: target, included: true, revision: revision)
                guard current else { return }
                revision = result.revision; selected.remove(target)
            }
            if current { dismiss() }
        } catch { if current { failed = true } }
    }
}

private struct SavedContactEndpointChoice: Identifiable {
    let id = UUID()
    let action: ContactAction
    let target: ContactTarget
}

// The exact saved record comes from an authorized picker or directory. This
// entry adds no endpoint lookup or navigation stack.
struct SavedContactCard: View {
    let reference: SavedContactReference
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab

    var body: some View {
        PrivateContactCard(target: .savedContact(reference), scope: scope, originatingTab: originatingTab,
            hidden: false, entry: { nil }, isBusy: { false }, mutationFailed: { false }, setHidden: nil,
            selection: { nil }, saved: { _ in }, openChat: { _ in })
    }
}

private struct PrivateContactCard: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let target: ContactTarget
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab
    let hidden: Bool
    let entry: () -> ContactDirectoryEntry?
    let isBusy: () -> Bool
    let mutationFailed: () -> Bool
    let setHidden: ((ContactDirectoryEntry) async -> Void)?
    let selection: () -> ContactNameSelection?
    let saved: (PrivateContactName) -> Void
    let openChat: (ChatLocator) -> Void
    @State private var workspaceActive = false
    @State private var action: ContactAction?
    @State private var editing = false
    @State private var deletedFromEditor = false
    @State private var endpointChoice: SavedContactEndpointChoice?
    @State private var communication: ContactActivityDestination?
    @State private var activityRead = UUID()
    @State private var recordFailed = false
    @State private var recordUnavailable = false
    @State private var recordReload = UUID()
    @State private var sharing = SavedContactSharePresentation()
    @State private var shareTask: Task<Void, Never>?
    private struct RecordRead: Equatable {
        let authorization: UUID
        let reference: SavedContactReference?
        let revision: UInt64
        let reload: UUID
        let active: Bool
    }

    private var readCurrent: Bool {
        workspaceActive && !deletedFromEditor && scenePhase != .background && state.privateContacts.canRead && state.selectedTab == originatingTab &&
            scope == state.personalPresentationScope && target.isValid &&
            (savedReference.map { $0.owner == state.currentMemberIdentity } ?? (entry() != nil))
    }
    private var current: Bool { readCurrent && !recordUnavailable }
    private var savedReference: SavedContactReference? {
        if case .savedContact(let reference) = target { return reference }
        return nil
    }
    private var editingSavedContact: Bool { editing && savedReference != nil }
    // Read the existing directory owner here, rather than freezing a busy value
    // when SwiftUI builds a navigation destination behind the system cover.
    private var busy: Bool { isBusy() }
    private var savedRecord: SavedPrivateContact? {
        guard current, let reference = savedReference else { return nil }
        return state.privateContacts.cachedSavedPrivateContact(reference)?.contact
    }
    private var contact: ContactDirectoryEntry? {
        guard let record = savedRecord else { return entry() }
        let title = [record.details.displayName, record.details.phones?.first?.value,
            record.details.emails?.first?.value].compactMap { $0 }.first { !$0.isEmpty } ?? "Contact"
        return .init(target: target, displayName: title, reasons: [.addressBook], actions: [])
    }

    @ViewBuilder private func cardHeader(_ contact: ContactDirectoryEntry) -> some View {
        if case .savedContact(let reference) = target {
            if savedRecord == nil {
                ContactCardIdentity(name: contact.displayName, identifier: "saved-contact") {
                    // The card owns the exact read. Use a neutral placeholder
                    // until it has the saved person's details.
                    SavedContactAvatar(name: contact.displayName, target: target, photo: SavedContactPhoto.none,
                        size: 240, available: { current })
                } actions: { EmptyView() }
            }
            SavedContactFields(reference: reference, scope: scope, hidden: hidden, available: { current },
                record: savedRecord, failed: recordFailed, retry: { recordReload = UUID() },
                choose: { if current && !hidden { endpointChoice = $0 } }, displayName: contact.displayName)
        } else {
            ContactCardIdentity(name: contact.displayName, identifier: "contact-card") {
                SavedContactAvatar(name: contact.displayName, target: target, size: 240, available: { current })
            } actions: {
                if !hidden, !contact.actions.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(contact.actions.filter { BasstokDistribution.includesPaidOffer || $0 != .call || $0.isAvailable(in: state) },
                                id: \.self) { proposed in
                            Button {
                                guard current, entry()?.actions.contains(proposed) == true else { return }
                                if proposed == .basstokMessage, let chat = entry()?.chat { openChat(chat) }
                                else { action = proposed }
                            } label: { ContactCardActionLabel(action: proposed) }
                            .buttonStyle(.plain)
                            .disabled(busy || !proposed.isAvailable(in: state))
                            .accessibilityLabel(proposed.title).accessibilityIdentifier("contact-action-" + proposed.rawValue)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var cardContents: some View {
        if readCurrent, recordUnavailable {
            if recordFailed {
                ContentUnavailableView {
                    SwiftUI.Label("Contact unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                } actions: { Button("Try again") { recordReload = UUID() } }
            } else { ProgressView("Loading contact…") }
        } else if current, let contact {
            cardHeader(contact)
            if let value = target.value {
                Section {
                    ContactCardValue(label: target.isEditablePhone ? "Phone" : "Email",
                        value: target.isEditablePhone ? PhoneCall.displayNumber(value) : value, accented: true)
                    if case .phone(let number) = target {
                        let presentation = PhoneNumberPresentation(e164: number)
                        if presentation.hasMetadata {
                            PhoneNumberMetadataView(presentation: presentation, includeCountry: true)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !hidden {
                PrivateContactActivitySection(target: target, scope: scope, originatingTab: originatingTab, refresh: activityRead, available: { current }, open: { if current { communication = .init(activity: $0) } })
            }
            if !hidden, case .savedContact(let reference) = target, savedRecord != nil {
                Section {
                    Button("Share Contact") {
                        guard current else { return }
                        shareTask?.cancel()
                        shareTask = Task { await sharing.prepare(reference, displayName: contact.displayName, state: state) }
                    }.disabled(busy || sharing.busy).accessibilityIdentifier("contact-share")
                }
            }
            if sharing.busy || sharing.failure != nil {
                Section {
                    if sharing.busy { ProgressView() }
                    if let failure = sharing.failure {
                        Text(shareFailure(failure)).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("contact-share-error")
                    }
                }
            }
            if let setHidden {
                Section {
                    Button { Task { if current { await setHidden(entry() ?? contact) } } } label: {
                        let action = hidden ? NativeFilingPresentation.returnTo(localized("Contacts")) : .archive
                        SwiftUI.Label(action.title, systemImage: action.symbol)
                            .foregroundStyle(action.tint)
                    }
                        .tint(.green)
                        .disabled(busy).accessibilityIdentifier("contact-visibility")
                    if busy { ProgressView() }
                    if mutationFailed() {
                        Text("Couldn’t update visibility. Try again.").font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("contact-visibility-error")
                    }
                } footer: {
                    if !hidden { Text("Archived contacts stay in Archived Contacts. Messages and calls are unchanged.") }
                }
            }
        } else if current, savedReference != nil {
            Section {
                if recordFailed {
                    Text("Couldn’t load contact details. Try again.")
                    Button("Try again") { recordReload = UUID() }
                } else { ProgressView("Loading contact…") }
            }
        } else if !workspaceActive {
            ProgressView("Loading contact…")
        } else {
            ContentUnavailableView(localized("Contact unavailable"), systemImage: "person.crop.circle")
        }
    }

    var body: some View {
        Form {
            cardContents.modifier(ContactCardRows())
        }
        .modifier(ContactCardCanvas())
        .listSectionSpacing(8)
        .contentMargins(.top, 0, for: .scrollContent)
        .navigationTitle(current ? "" : "Contact")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if current {
                if savedRecord != nil || target.isEditablePhone {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") {
                            if current { shareTask?.cancel(); sharing.clear(); editing = true }
                        }
                            .fontWeight(.semibold)
                            .disabled(busy || sharing.busy).accessibilityIdentifier("contact-edit")
                    }
                }
            }
        }
        // A full-screen edit is still this card's task. Keep the originating
        // workspace alive while it is covered; scope/access changes still retire
        // both immediately. The modal owns its native navigation bar, not data.
        .fullScreenCover(isPresented: Binding(get: { editingSavedContact }, set: { if !$0 { editing = false } }), onDismiss: {
            if deletedFromEditor { dismiss() }
        }) {
            if let reference = savedReference {
                SavedContactEditor(state: state, reference: reference, scope: scope, originatingTab: originatingTab,
                    displayName: contact?.displayName ?? "Contact", available: { current }, close: { editing = false },
                    deleted: {
                        deletedFromEditor = true; recordUnavailable = true; retirePrivatePresentation()
                    }, unavailable: { if readCurrent { retireDeniedRecord() } })
            }
        }
        .sheet(isPresented: Binding(get: { editing && savedReference == nil }, set: { editing = $0 })) {
            if case .phone(let number) = target {
                PrivateContactNameEditor(number: number, hidden: hidden, scope: scope, selection: selection(),
                    available: { current }, saved: saved)
            }
        }
        .sheet(item: $action) { selected in
            PrivateContactActionView(action: selected, target: target, scope: scope,
                available: { current && !hidden && entry()?.actions.contains(selected) == true })
        }
        .sheet(item: $endpointChoice) { selected in
            PrivateContactActionView(action: selected.action, target: selected.target, scope: scope,
                available: { current && savedRecord != nil && !hidden })
        }
        .sheet(item: $communication, onDismiss: { activityRead = UUID() }) { selected in
            NavigationStack {
                Group {
                    if current {
                        switch selected.activity.source {
                        case .phoneSelection, .chatDeletion, .emailDeletion: EmptyView()
                        case .call:
                            if let call = selected.activity.call {
                                RecentPhoneCallDetail(call: .init(call: call, active: false), name: contact?.displayName ?? "Contact", sourceAccountID: state.currentMemberIdentity?.accountID ?? "")
                            }
                        case .text(_, let id): PersonalTextReceiptView(recordID: id)
                        case .fax(_, let id): PrivatePhoneFaxReceiptSheet(recordID: id)
                        case .email(let locator): MailboxThreadView(destination: locator, exact: true)
                        case .emailDraft:
                            PrivateContactDraftActivityView(target: target, activity: selected.activity, scope: scope,
                                available: { current }, close: { communication = nil })
                        case .message(let chat, let id, _): ChatDetailView(destination: .init(chatID: chat, messageID: id))
                        }
                    }
                }
                .toolbar {
                    if selected.activity.kind != .emailDraft {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { communication = nil } }
                    }
                }
            }
        }
        .sheet(item: Binding(get: { sharing.request }, set: { _ in sharing.clear() })) { request in
            SavedContactShareSheet(request: request, hasAccess: current && !hidden && sharing.isCurrent(request, state: state)) {
                if sharing.request?.id == request.id { sharing.clear() }
            }
        }
        .task(id: RecordRead(authorization: state.sessionAuthorizationContextID, reference: savedReference,
            revision: state.privateContacts.revision, reload: recordReload, active: readCurrent)) { await loadSavedRecord() }
        .onChange(of: current) { _, valid in if !valid { retirePrivatePresentation() } }
        .onChange(of: target) { _, _ in
            retirePrivatePresentation(); recordUnavailable = false; recordFailed = false; deletedFromEditor = false
        }
        .onAppear { workspaceActive = true }
        .onDisappear {
            if !editingSavedContact { workspaceActive = false; retirePrivatePresentation() }
        }
    }

    private func retirePrivatePresentation() {
        action = nil; endpointChoice = nil; communication = nil; editing = false
        shareTask?.cancel(); sharing.clear()
    }

    private func retireDeniedRecord() {
        let firstDenial = !recordUnavailable
        recordUnavailable = true; retirePrivatePresentation()
        if firstDenial { state.privateContacts.contactsChanged() }
    }

    private func loadSavedRecord() async {
        recordFailed = false
        guard readCurrent, case .savedContact(let reference) = target else { return }
        do {
            _ = try await state.privateContacts.savedPrivateContact(reference)
            guard !Task.isCancelled, readCurrent else { return }
            recordUnavailable = false
        } catch {
            guard !Task.isCancelled, readCurrent else { return }
            if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                // Refresh the existing directory owner once, rather than
                // retaining its old name or making this card another owner.
                retireDeniedRecord()
            }
            recordFailed = true
        }
    }

    private func shareFailure(_ failure: SavedContactSharePresentation.Failure) -> String {
        switch failure {
        case .unavailable: "Couldn’t prepare this contact for sharing. Try again."
        case .tooLarge: "This contact is too large to share."
        case .unsupported(let fields): "iOS can’t share the supplied " + fields.map(\.sharingLabel).joined(separator: ", ") + " without changing them."
        }
    }
}

private extension SavedContactSharing.Field {
    var sharingLabel: String {
        switch self {
        case .name: "name"
        case .phoneticName: "phonetic name"
        case .previousName: "previous name"
        case .organization: "work details"
        case .phoneticOrganization: "phonetic work details"
        case .phones: "phone numbers"
        case .emails: "email addresses"
        case .urls: "websites"
        case .postalAddresses: "postal addresses"
        case .birthday: "birthday"
        case .alternateBirthday: "alternate birthday"
        case .dates: "dates"
        case .socialAddresses: "social addresses"
        case .socialIdentifiers: "social account identifiers"
        case .instantAddresses: "instant messaging addresses"
        case .relations: "related names"
        case .photo: "photo"
        }
    }
}

// The native share sheet owns the transfer UI. No file or remote photo is made.
private struct SavedContactShareSheet: UIViewControllerRepresentable {
    let request: SavedContactSharePresentation.Request
    let hasAccess: Bool
    let finished: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        guard hasAccess else {
            let completion = finished
            Task { @MainActor in completion() }
            return UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: []))
        }
        let provider = NSItemProvider(item: request.payload.data as NSData, typeIdentifier: UTType.vCard.identifier)
        provider.suggestedName = request.payload.filename
        let omitted = request.payload.omissions.map(\.sharingLabel)
        let title = request.displayName + (omitted.isEmpty ? "" : "\nNot included: " + omitted.joined(separator: ", ") + ".")
        let metadata = LPLinkMetadata(); metadata.title = title
        let configuration = UIActivityItemsConfiguration(itemProviders: [provider])
        configuration.metadataProvider = { $0 == .title ? title : nil }
        configuration.perItemMetadataProvider = { index, key in
            guard index == 0 else { return nil }
            switch key {
            case .title: return title
            case .linkPresentationMetadata: return metadata
            default: return nil
            }
        }
        let controller = UIActivityViewController(activityItemsConfiguration: configuration)
        let completion = finished
        controller.completionWithItemsHandler = { _, _, _, _ in Task { @MainActor in completion() } }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        if !hasAccess {
            controller.activityItemsConfiguration = UIActivityItemsConfiguration(itemProviders: [])
            controller.dismiss(animated: false)
            let completion = finished
            Task { @MainActor in completion() }
        }
    }
    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: ()) {
        controller.completionWithItemsHandler = nil
        controller.activityItemsConfiguration = UIActivityItemsConfiguration(itemProviders: [])
    }
}


private struct ContactActivityDestination: Identifiable {
    let id = UUID()
    let activity: ContactActivity
}

private struct PrivateContactActivitySection: View {
    @Environment(AppState.self) private var state
    let target: ContactTarget
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab
    let refresh: UUID
    let available: () -> Bool
    let open: (ContactActivity) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = PrivateContactActivityPresentation()
    private struct Read: Equatable {
        let authorization: UUID
        let revision: UInt64
        let refresh: UUID
        let active: Bool
    }
    private var current: Bool {
        available() && scope == state.personalPresentationScope && state.privateContacts.canRead && state.selectedTab == originatingTab
    }
    var body: some View {
        Section("Recent activity") {
            ForEach(current && model.canPresent(target: target, state: state, originatingTab: originatingTab) ? model.items : []) { activity in
                if activity.canOpen {
                    Button {
                        Task {
                            guard current, let exact = await model.resolve(activity, target: target, state: state), current else { return }
                            open(exact)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                SwiftUI.Label(activity.text, systemImage: activity.kind.symbol)
                                if let status = activity.draft?.status { Text(status).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }.disabled(model.busy).accessibilityIdentifier("contact-activity-" + activity.kind.rawValue)
                } else {
                    SwiftUI.Label(activity.text, systemImage: activity.kind.symbol)
                        .accessibilityIdentifier("contact-activity-" + activity.kind.rawValue)
                }
            }
            if model.failed || model.openFailed {
                Text(model.restartRequired ? "Activity changed. Refresh to continue." : model.openFailed ?
                    "Couldn’t open this item. Refresh and try again." : "Couldn’t load activity. Try again.")
                    .foregroundStyle(.secondary).accessibilityIdentifier("contact-activity-error")
                Button(model.restartRequired || model.openFailed ? "Refresh" : "Try again") { Task { if current { await model.load(target: target, state: state, originatingTab: originatingTab) } } }
                    .disabled(model.busy).accessibilityIdentifier("contact-activity-retry")
            } else if current, model.canPresent(target: target, state: state, originatingTab: originatingTab), model.loaded && model.items.isEmpty {
                Text("No recent activity").foregroundStyle(.secondary).accessibilityIdentifier("contact-activity-empty")
            }
            if model.nextCursor != nil {
                Button("Load more") { Task { if current { await model.load(target: target, state: state, originatingTab: originatingTab, more: true) } } }
                    .disabled(model.busy).accessibilityIdentifier("contact-activity-more")
            }
            if model.discardedEarlier {
                Button("Back to latest") { Task { if current { await model.load(target: target, state: state, originatingTab: originatingTab) } } }.disabled(model.busy)
            }
        }
        .task(id: Read(authorization: state.sessionAuthorizationContextID,
            revision: state.privateContacts.revision, refresh: refresh, active: current)) {
                if current { await model.load(target: target, state: state, originatingTab: originatingTab) }
                else if scope != state.personalPresentationScope || !state.privateContacts.canRead { model.clear() }
                else { model.suspendReads() }
            }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, current { Task { await model.load(target: target, state: state, originatingTab: originatingTab) } }
            else if phase == .background { model.suspendReads() }
        }
        .onChange(of: current) { _, valid in
            if !valid {
                if scope != state.personalPresentationScope || !state.privateContacts.canRead { model.clear() }
                else { model.suspendReads() }
            }
        }
        .onDisappear { model.suspendReads() }
    }
}

private struct PrivateContactDraftActivityView: View {
    @Environment(AppState.self) private var state
    let target: ContactTarget
    let activity: ContactActivity
    let scope: PersonalPresentation.Scope
    let available: () -> Bool
    let close: () -> Void
    @State private var value: ContactDraftOpen?
    @State private var failed = false
    private var current: Bool { available() && scope == state.personalPresentationScope && state.privateContacts.canRead }
    var body: some View {
        Group {
            if current, let value {
                if value.email.savedDraft != nil { MailboxEmailComposer(mailbox: value.mailbox, existingDraft: value.email) }
                else { MailboxThreadView(destination: value.email.locator(in: value.mailbox), exact: true) }
            } else if failed {
                ContentUnavailableView {
                    SwiftUI.Label("Draft changed or unavailable", systemImage: "doc")
                } actions: { Button("Try again") { Task { await load() } } }
            } else { ProgressView() }
        }
        .toolbar {
            // The existing composer owns Cancel/Done. This root owns dismissal
            // only while loading, unavailable, or reading the exact result.
            if !current || value?.email.savedDraft == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: close) }
            }
        }
        .task(id: state.sessionAuthorizationContextID) { await load() }
        .onChange(of: current) { _, valid in if !valid { value = nil } }
        .onDisappear { value = nil }
    }
    private func load() async {
        value = nil; failed = false
        guard current else { return }
        do {
            let loaded = try await state.privateContacts.contactDraftOpen(target: target, activity: activity)
            guard current, !Task.isCancelled else { return }
            value = loaded
        } catch { if current, !Task.isCancelled { failed = true } }
    }
}

private struct PrivateContactNameEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let number: String
    let hidden: Bool
    let scope: PersonalPresentation.Scope
    let selection: ContactNameSelection?
    let available: () -> Bool
    let saved: (PrivateContactName) -> Void
    @State private var model = PrivateContactNamePresentation()
    @State private var name = ""

    private var current: Bool {
        scope == state.personalPresentationScope && state.privateContacts.canRead &&
            state.selectedTab == .contacts && available()
    }
    private var canSave: Bool {
        current && model.value != nil && !model.busy && !model.conflict && name != model.value?.name &&
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 512 &&
            !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    var body: some View {
        NavigationStack {
            Form {
                if current {
                    Section {
                        TextField("Name", text: $name).textContentType(.name).textInputAutocapitalization(.words)
                            .disabled(model.value == nil || model.busy).accessibilityIdentifier("contact-edit-name")
                        LabeledContent("Phone", value: PhoneCall.displayNumber(number))
                            .accessibilityIdentifier("contact-edit-number")
                    } footer: { Text("Saved only in your Basstok contacts. Your iPhone contacts are unchanged.") }
                    if model.failed {
                        Section {
                            Text(model.conflict ? "Contacts changed. Reload before saving." :
                                model.value == nil ? "Couldn’t load contact. Try again." : "Couldn’t save contact. Try again.")
                                .foregroundStyle(.secondary).accessibilityIdentifier("contact-edit-error")
                            if model.value == nil || model.conflict {
                                Button("Reload") { Task { await load(selection: nil) } }
                                    .accessibilityIdentifier("contact-edit-reload")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Edit Contact").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.clear(); name = ""; dismiss() }
                        .disabled(model.busy && model.value != nil).accessibilityIdentifier("contact-edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            guard current, let result = await model.save(name: name, state: state), current else { return }
                            saved(result); dismiss()
                        }
                    }.disabled(!canSave).accessibilityIdentifier("contact-edit-save")
                }
            }
        }
        .interactiveDismissDisabled(model.busy && model.value != nil)
        .task { await load(selection: selection) }
        .onChange(of: current) { _, valid in if !valid { model.clear(); name = ""; dismiss() } }
        .onDisappear { model.clear(); name = "" }
    }

    private func load(selection: ContactNameSelection?) async {
        guard current else { return }
        await model.load(number: number, selection: selection, hidden: hidden, state: state)
        if current, let value = model.value { name = value.name }
    }
}


// The caller owns the exact read and selected-source publication fence. This
// adapter shares presentation without borrowing the Contacts tab's navigation.
struct SavedContactReadOnlyFields: View {
    @Environment(AppState.self) private var state
    let reference: SavedContactReference
    let scope: PersonalPresentation.Scope
    let record: SavedPrivateContact
    let available: () -> Bool

    private var current: Bool {
        available() && state.privateContacts.canRead && scope == state.personalPresentationScope &&
            reference.isValid && reference.owner == state.currentMemberIdentity &&
            record.id == reference.contactID && record.isValid
    }

    var body: some View {
        if current {
            SavedContactFields(reference: reference, scope: scope, hidden: false, available: { current },
                record: record, failed: false, retry: {}, choose: { _ in }, mode: .readOnly)
        }
    }
}

private enum SavedContactFieldMode { case interactive, readOnly }

private struct ContactLabelSelection {
    let value: Binding<String>
    let kind: ContactLabelKind
    let available: @MainActor () -> Bool
}

// Labels edit the same unsaved form value, within its existing navigation stack.
private struct ContactLabelEditor: View {
    @Environment(\.dismiss) private var dismiss
    let selection: ContactLabelSelection
    @State private var custom = ""
    private var current: Bool { selection.available() }
    private var choices: [String] {
        var known = selection.kind.choices
        let current = selection.value.wrappedValue
        if !current.isEmpty, !known.contains(current) {
            let display = CNLabeledValue<NSString>.localizedString(forLabel: current)
            if let sameDisplay = known.firstIndex(where: { CNLabeledValue<NSString>.localizedString(forLabel: $0) == display }) {
                known[sameDisplay] = current
            } else { known.insert(current, at: 0) }
        }
        return known
    }
    var body: some View {
        List {
            if current {
            Section {
                ForEach(choices, id: \.self) { label in
                    Button {
                        guard current else { return }
                        selection.value.wrappedValue = label
                        dismiss()
                    } label: {
                        HStack {
                            Text(verbatim: CNLabeledValue<NSString>.localizedString(forLabel: label)).foregroundStyle(Color.primary)
                            Spacer()
                            if selection.value.wrappedValue == label { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
            Section {
                TextField("Custom label", text: $custom).onSubmit { useCustom() }
                    .accessibilityIdentifier("saved-contact-custom-label")
            }
            } else { ContentUnavailableView("Contact unavailable", systemImage: "person.crop.circle") }
        }
        .navigationTitle("Label").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark", action: useCustom).labelStyle(.iconOnly)
                    .disabled(!current || custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onChange(of: current) { _, valid in if !valid { custom = ""; dismiss() } }
    }
    private func useCustom() {
        guard current, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        selection.value.wrappedValue = custom
        dismiss()
    }
}

// Edits a copy of the full record; undisplayed details survive.
private struct SavedContactEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let reference: SavedContactReference
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab
    let displayName: String
    let available: () -> Bool
    let close: () -> Void
    let deleted: () -> Void
    let unavailable: () -> Void
    @State private var model: SavedContactEditPresentation
    @State private var confirmingDelete = false
    @State private var revealedNames: Set<PartialKeyPath<SavedContactName>> = []
    @State private var revealedWork: Set<PartialKeyPath<SavedContactOrganization>> = []
    @State private var labelSelection: ContactLabelSelection?
    @State private var photoEditing = MediaLibraryEditing()
    @State private var photoPreview: CGImage?
    @ScaledMetric(relativeTo: .body) private var fieldActionSize: CGFloat = 22
    private enum Field: Hashable {
        case name(PartialKeyPath<SavedContactName>)
        case organization(PartialKeyPath<SavedContactOrganization>)
        case channelValue(PartialKeyPath<SavedContactDetails>, Int)
        case postal(Int, PartialKeyPath<SavedContactPostalAddress>)
    }
    @FocusState private var focusedField: Field?

    init(state: AppState, reference: SavedContactReference, scope: PersonalPresentation.Scope, originatingTab: AppTab,
         displayName: String, available: @escaping () -> Bool, close: @escaping () -> Void,
         deleted: @escaping () -> Void, unavailable: @escaping () -> Void) {
        self.reference = reference; self.scope = scope; self.originatingTab = originatingTab
        self.displayName = displayName; self.available = available; self.close = close
        self.deleted = deleted; self.unavailable = unavailable
        let model = SavedContactEditPresentation()
        model.seed(reference, state: state, originatingTab: originatingTab)
        _model = State(initialValue: model)
    }
    private var current: Bool {
        available() && scope == state.personalPresentationScope && state.privateContacts.canRead &&
            state.selectedTab == originatingTab && reference.owner == state.currentMemberIdentity
    }
    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                Form {
                    if current, model.failed {
                        Section {
                            Text(model.original == nil ? "Couldn’t load contact. Try again." :
                                "Couldn’t confirm every change. Reload to check what was saved.")
                                .accessibilityIdentifier("saved-contact-edit-error")
                            Button("Reload") { Task { await loadRecord() } }
                                .accessibilityIdentifier("saved-contact-edit-reload")
                        }
                        .id("saved-contact-edit-recovery")
                    }
                    if current, model.original != nil {
                        Section {
                            VStack(spacing: 12) {
                                SavedContactAvatar(name: displayName, target: .savedContact(reference),
                                    photo: model.photoChange == .remove ? SavedContactPhoto.none : (model.details.photo ?? SavedContactPhoto.none),
                                    size: 175, preview: photoPreview, fallback: model.details.avatarFallback,
                                    portraitName: model.details.name,
                                    available: { current })
                                    .accessibilityIdentifier("saved-contact-edit-avatar")
                                photoButton
                            }.frame(maxWidth: .infinity)
                        }.listRowBackground(Color.clear).listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
                        Section {
                            if showsName(\.prefix) { nameField("Prefix", \.prefix) }
                            nameField("First name", \.given).textContentType(.givenName).accessibilityIdentifier("saved-contact-edit-given")
                            if showsName(\.middle) { nameField("Middle name", \.middle).textContentType(.middleName) }
                            nameField("Last name", \.family).textContentType(.familyName).accessibilityIdentifier("saved-contact-edit-family")
                            if showsName(\.suffix) { nameField("Suffix", \.suffix) }
                            organizationField("Company", \.name).textContentType(.organizationName).accessibilityIdentifier("saved-contact-edit-company")
                            if showsName(\.nickname) { nameField("Nickname", \.nickname).textContentType(.nickname) }
                            if showsName(\.phoneticGiven) { nameField("Phonetic first name", \.phoneticGiven) }
                            if showsName(\.phoneticMiddle) { nameField("Phonetic middle name", \.phoneticMiddle) }
                            if showsName(\.phoneticFamily) { nameField("Phonetic last name", \.phoneticFamily) }
                            if showsName(\.previousFamily) { nameField("Previous last name", \.previousFamily) }
                            if showsWork(\.title) { organizationField("Job title", \.title).textContentType(.jobTitle) }
                            if showsWork(\.department) { organizationField("Department", \.department) }
                            if showsWork(\.phoneticName) { organizationField("Phonetic company name", \.phoneticName) }
                        }
                        channels("Phone", key: \.phones, keyboard: .phonePad)
                        channels("Email", key: \.emails, keyboard: .emailAddress)
                        channels("Website", key: \.urls, keyboard: .URL)
                        Section {
                            ForEach(Array((model.details.postalAddresses ?? []).indices), id: \.self) { index in
                                HStack(alignment: .top, spacing: 8) {
                                    Button(role: .destructive) {
                                        if model.details.postalAddresses?.indices.contains(index) == true {
                                            model.details.postalAddresses?.remove(at: index)
                                        }
                                    } label: {
                                        Image(systemName: "minus.circle.fill").font(.system(size: min(42, fieldActionSize))).foregroundStyle(.red)
                                            .frame(width: 44, height: 44).contentShape(Rectangle())
                                    }.buttonStyle(.plain).accessibilityLabel("Remove address")
                                    labelButton(Binding(get: {
                                        guard let addresses = model.details.postalAddresses, addresses.indices.contains(index) else { return "" }
                                        return addresses[index].label
                                    }, set: { label in
                                        if model.details.postalAddresses?.indices.contains(index) == true {
                                            model.details.postalAddresses?[index].label = label
                                        }
                                    }), kind: .address).accessibilityIdentifier("saved-contact-label-address-\(index)")
                                    VStack(alignment: .leading, spacing: 12) {
                                    postalField("Street", index, \.street, multiline: true)
                                    postalField("City", index, \.city); postalField("State or region", index, \.region)
                                    postalField("Postal code", index, \.postalCode); postalField("Country", index, \.country)
                                    DisclosureGroup("More address fields") {
                                        postalField("Country code", index, \.countryCode)
                                        postalField("Sublocality", index, \.sublocality); postalField("Subregion", index, \.subregion)
                                    }
                                    }
                                }
                            }
                            if (model.details.postalAddresses?.count ?? 0) < 64 {
                                Button {
                                    model.details.postalAddresses = (model.details.postalAddresses ?? []) + [
                                        .init(label: ContactLabelKind.address.defaultLabel, street: "", city: "", region: "", postalCode: "", country: "",
                                            countryCode: "", sublocality: "", subregion: "")]
                                } label: {
                                    HStack(spacing: 16) {
                                        Image(systemName: "plus.circle.fill").font(.system(size: min(42, fieldActionSize))).foregroundStyle(.green)
                                        Text("add address").foregroundStyle(.primary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityLabel("Add address")
                            }
                        }
                        if hasAdditionalFields { Section {
                            Menu("add field") {
                                revealName("Prefix", \.prefix); revealName("Middle name", \.middle)
                                revealName("Suffix", \.suffix); revealName("Nickname", \.nickname)
                                revealName("Phonetic first name", \.phoneticGiven)
                                revealName("Phonetic middle name", \.phoneticMiddle)
                                revealName("Phonetic last name", \.phoneticFamily)
                                revealName("Previous last name", \.previousFamily)
                                revealWork("Job title", \.title); revealWork("Department", \.department)
                                revealWork("Phonetic company name", \.phoneticName)
                            }
                        } }
                        Section {
                            Button("Delete Contact", role: .destructive) { confirmingDelete = true }
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("saved-contact-delete")
                        } footer: {
                            Text("Changes apply only to Basstok.")
                        }
                        .disabled(model.requiresReload)
                    }
                }
                .listSectionSpacing(16)
                .contentMargins(.top, 0, for: .scrollContent)
                .contentMargins(.horizontal, 20, for: .scrollContent)
                .allowsHitTesting(!model.busy)
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: model.failed) { _, failed in
                    if current, failed {
                        focusedField = nil
                        scroll.scrollTo("saved-contact-edit-recovery", anchor: .top)
                    }
                }
                .navigationTitle("").navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    if labelSelection == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark", action: retireEditor).labelStyle(.iconOnly)
                            .disabled(model.busy && model.original != nil)
                            .accessibilityIdentifier("saved-contact-edit-cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", systemImage: "checkmark") { Task {
                            if current, await model.change(.save, state: state), current { close() }
                        } }.labelStyle(.iconOnly).buttonStyle(.borderedProminent).buttonBorderShape(.circle)
                            .disabled(!current || !model.canSave).accessibilityIdentifier("saved-contact-edit-save")
                    }
                    }
                }
                .navigationDestination(isPresented: Binding(get: { labelSelection != nil }, set: { if !$0 { labelSelection = nil } })) {
                    if let labelSelection { ContactLabelEditor(selection: labelSelection) }
                }
                .confirmationDialog("Delete Contact?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete Contact", role: .destructive) { Task {
                        if current, await model.change(.delete, state: state), current { close(); deleted() }
                    } }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("This removes only the saved Basstok contact. Your iPhone contacts are unchanged. Calls and messages are kept.") }
            }
        }
        .modifier(MediaLibraryEditor(editor: photoEditing, purpose: .avatar) { media, fence in
            guard current, state.canPublishPresentation(fence), case .photo(let data) = media,
                  case .image(let image) = PickedContactPhoto.supplied(data) else { return }
            model.photoChange = .replace(image)
            photoPreview = attachmentThumbnail(data, maximumPixelSize: 1000)
        })
        .modifier(MediaEditingWorkspace())
        .interactiveDismissDisabled(model.busy && model.original != nil)
        .task { await loadRecord() }
        .onChange(of: current) { _, valid in if !valid { retireEditor() } }
        // Native cover dismissal and removal of the originating presentation
        // both retire this editor, including pending media and late completions.
        .onDisappear(perform: retireEditor)
    }

    private func retireEditor() {
        confirmingDelete = false; labelSelection = nil; focusedField = nil
        photoEditing.cancel(); photoPreview = nil; model.clear(); close()
    }

    private func loadRecord() async {
        guard current else { return }
        photoEditing.cancel(); photoPreview = nil
        let result = await model.load(reference, state: state, originatingTab: originatingTab)
        if current, result == .unavailable { unavailable() }
    }

    private var hasPhoto: Bool {
        switch model.photoChange {
        case .replace: true
        case .remove: false
        case .unchanged: if case .asset? = model.details.photo { true } else { false }
        }
    }
    @ViewBuilder private var photoButton: some View {
        Group {
            if hasPhoto {
                Menu("Change Photo") {
                    Button("Choose Photo", systemImage: "photo.on.rectangle") { choosePhoto() }
                    Button("Remove Photo", systemImage: "trash", role: .destructive) {
                        model.photoChange = model.original?.contact.details.photo == nil ? .unchanged : .remove
                        photoPreview = nil
                    }
                }
            } else { Button("Add Photo", action: choosePhoto) }
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary).tint(.secondary)
        .disabled(model.busy || model.requiresReload || photoEditing.operation != nil)
        .accessibilityIdentifier("saved-contact-edit-photo")
    }
    private func choosePhoto() {
        guard current, !model.busy, !model.requiresReload else { return }
        focusedField = nil
        photoEditing.choose(state: state, purpose: .avatar)
    }

    private func nameField(_ title: String, _ key: WritableKeyPath<SavedContactName, String?>) -> some View {
        TextField(title, text: Binding(get: { model.details.name?[keyPath: key] ?? "" }, set: { value in
            var name = model.details.name ?? .init()
            name[keyPath: key] = value.isEmpty ? nil : value
            model.details.name = name
        })).textInputAutocapitalization(.words).focused($focusedField, equals: .name(key))
    }
    private func showsName(_ key: KeyPath<SavedContactName, String?>) -> Bool {
        revealedNames.contains(key) || model.details.name?[keyPath: key]?.isEmpty == false
    }
    private var hasAdditionalFields: Bool {
        let names: [KeyPath<SavedContactName, String?>] = [\.prefix, \.middle, \.suffix, \.nickname,
            \.phoneticGiven, \.phoneticMiddle, \.phoneticFamily, \.previousFamily]
        let work: [KeyPath<SavedContactOrganization, String?>] = [\.title, \.department, \.phoneticName]
        return names.contains { !showsName($0) } || work.contains { !showsWork($0) }
    }
    private func showsWork(_ key: KeyPath<SavedContactOrganization, String?>) -> Bool {
        revealedWork.contains(key) || model.details.organization?[keyPath: key]?.isEmpty == false
    }
    @ViewBuilder private func revealName(_ title: String, _ key: KeyPath<SavedContactName, String?>) -> some View {
        if !showsName(key) { Button(title) { revealedNames.insert(key) } }
    }
    @ViewBuilder private func revealWork(_ title: String, _ key: KeyPath<SavedContactOrganization, String?>) -> some View {
        if !showsWork(key) { Button(title) { revealedWork.insert(key) } }
    }
    private func organizationField(_ title: String, _ key: WritableKeyPath<SavedContactOrganization, String?>) -> some View {
        TextField(title, text: Binding(get: { model.details.organization?[keyPath: key] ?? "" }, set: { value in
            var organization = model.details.organization ?? .init()
            organization[keyPath: key] = value.isEmpty ? nil : value
            model.details.organization = organization
        })).focused($focusedField, equals: .organization(key))
    }
    private func channels(_ title: String, key: WritableKeyPath<SavedContactDetails, [SavedContactChannel]?>,
                          keyboard: UIKeyboardType) -> some View {
        let kind: ContactLabelKind = keyboard == .phonePad ? .phone : keyboard == .emailAddress ? .email : .website
        let addLabel = localized("add " + title.lowercased())
        let removeLabel = localized("Remove " + title.lowercased())
        return Section {
            ForEach(Array((model.details[keyPath: key] ?? []).indices), id: \.self) { index in
                HStack(spacing: 8) {
                    Button(role: .destructive) {
                        if model.details[keyPath: key]?.indices.contains(index) == true { model.details[keyPath: key]?.remove(at: index) }
                    } label: {
                        Image(systemName: "minus.circle.fill").font(.system(size: min(42, fieldActionSize))).foregroundStyle(.red)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(removeLabel)
                        .accessibilityIdentifier("saved-contact-remove-" + title.lowercased() + "-\(index)")
                    let channelLayout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(spacing: 8))
                    channelLayout {
                        labelButton(Binding(get: {
                            guard let values = model.details[keyPath: key], values.indices.contains(index) else { return "" }
                            return values[index].label
                        }, set: {
                            if model.details[keyPath: key]?.indices.contains(index) == true { model.details[keyPath: key]?[index].label = $0 }
                        }), kind: kind)
                            .accessibilityIdentifier("saved-contact-label-" + title.lowercased() + "-\(index)")
                        if !dynamicTypeSize.isAccessibilitySize { Divider().frame(height: 36) }
                        TextField(localized(title), text: Binding(get: {
                            guard let values = model.details[keyPath: key], values.indices.contains(index) else { return "" }
                            return keyboard == .phonePad ? contactPhoneDisplay(values[index].value) : values[index].value
                        }, set: {
                            if model.details[keyPath: key]?.indices.contains(index) == true { model.details[keyPath: key]?[index].value = $0 }
                        }))
                            .foregroundStyle(.tint)
                            .keyboardType(keyboard).textInputAutocapitalization(.never).autocorrectionDisabled().focused($focusedField, equals: .channelValue(key, index))
                            .accessibilityIdentifier("saved-contact-edit-" + title.lowercased() + "-\(index)")
                    }
                }.listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            if (model.details[keyPath: key]?.count ?? 0) < 64 {
                Button {
                    model.details[keyPath: key] = (model.details[keyPath: key] ?? []) + [.init(label: kind.defaultLabel, value: "")]
                } label: {
                    HStack(spacing: 16) {
                        Image(systemName: "plus.circle.fill").font(.system(size: min(42, fieldActionSize))).foregroundStyle(.green)
                        Text(addLabel).foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(addLabel)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .accessibilityIdentifier("saved-contact-add-" + title.lowercased())
            }
        }
    }
    private func labelButton(_ value: Binding<String>, kind: ContactLabelKind) -> some View {
        Button {
            focusedField = nil
            labelSelection = ContactLabelSelection(value: value, kind: kind, available: { current })
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: CNLabeledValue<NSString>.localizedString(forLabel: kind.defaulting(value.wrappedValue)))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(.tertiaryLabel))
            }.frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 76, alignment: .trailing)
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.tint)
            .accessibilityLabel(CNLabeledValue<NSString>.localizedString(forLabel: kind.defaulting(value.wrappedValue)))
    }
    private func postalField(_ title: String, _ index: Int, _ key: WritableKeyPath<SavedContactPostalAddress, String>,
                             multiline: Bool = false) -> some View {
        TextField(title, text: Binding(get: {
            guard let values = model.details.postalAddresses, values.indices.contains(index) else { return "" }
            return values[index][keyPath: key]
        }, set: {
            if model.details.postalAddresses?.indices.contains(index) == true { model.details.postalAddresses?[index][keyPath: key] = $0 }
        }), axis: multiline ? .vertical : .horizontal).focused($focusedField, equals: .postal(index, key))
    }
}

private extension ContactTarget {
    var isEditablePhone: Bool { if case .phone(let number) = self { PhoneCall.validNumber(number) } else { false } }
}

// Native display formatting only. Local/unsupported input remains literal and
// dispatch continues to use the supplied record value, without a guessed region.
private func contactPhoneDisplay(_ value: String) -> String {
    guard value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("+"), let number = pickedPhoneNumber(value) else { return value }
    return PhoneCall.displayNumber(number)
}

private struct SavedContactFields: View {
    @Environment(AppState.self) private var state
    let reference: SavedContactReference
    let scope: PersonalPresentation.Scope
    let hidden: Bool
    let available: () -> Bool
    let record: SavedPrivateContact?
    let failed: Bool
    let retry: () -> Void
    let choose: (SavedContactEndpointChoice) -> Void
    var mode: SavedContactFieldMode = .interactive
    var displayName: String? = nil
    private var current: Bool {
        available() && scope == state.personalPresentationScope && reference.owner == state.currentMemberIdentity
    }

    var body: some View {
        Group {
            if current, let details = record?.details {
                if mode == .interactive, let displayName {
                    let actions = quickActions(details)
                    ContactCardIdentity(name: displayName, identifier: "saved-contact", subtitle: details.organization?.name) {
                        SavedContactAvatar(name: displayName, target: .savedContact(reference),
                            photo: details.photo ?? SavedContactPhoto.none, size: 240,
                            fallback: details.avatarFallback, portraitName: details.name, available: { current })
                    } actions: {
                        if !hidden, !actions.isEmpty {
                            HStack(spacing: 8) {
                                ForEach(actions, id: \.self) { action in
                                    quickAction(action, details: details)
                                }
                            }
                        }
                    }
                }
                if mode == .readOnly, let name = details.name {
                    let populated = [name.prefix, name.given, name.middle, name.family, name.suffix, name.nickname,
                        name.phoneticGiven, name.phoneticMiddle, name.phoneticFamily, name.previousFamily].filter { hasText($0) }.count
                    if populated > 0 {
                        Section {
                            field("Prefix", name.prefix, showLabel: populated > 1); field("First name", name.given, showLabel: populated > 1)
                            field("Middle name", name.middle, showLabel: populated > 1); field("Last name", name.family, showLabel: populated > 1)
                            field("Suffix", name.suffix, showLabel: populated > 1); field("Nickname", name.nickname, showLabel: populated > 1)
                            field("Phonetic first name", name.phoneticGiven, showLabel: populated > 1)
                            field("Phonetic middle name", name.phoneticMiddle, showLabel: populated > 1)
                            field("Phonetic last name", name.phoneticFamily, showLabel: populated > 1)
                            field("Previous last name", name.previousFamily, showLabel: populated > 1)
                        }
                    }
                }
                if let organization = details.organization,
                   [mode == .readOnly || displayName == nil ? organization.name : nil,
                    organization.title, organization.department, organization.phoneticName].contains(where: hasText) {
                    Section {
                        if mode == .readOnly || displayName == nil { field("Company", organization.name) }
                        field("Job title", organization.title)
                        field("Department", organization.department); field("Phonetic company name", organization.phoneticName)
                    }
                }
                ForEach(Array((details.phones ?? []).enumerated()), id: \.offset) { index, phone in
                    Section {
                            VStack(alignment: .leading, spacing: 6) {
                                let presentation = SavedContactPhonePresentation(phone)
                                if mode == .interactive, !hidden, let primary = presentation.primaryActions.first,
                                   primary.isAvailable(in: state), pickedPhoneNumber(phone.value) != nil {
                                    Button {
                                        if current { choose(.init(action: primary, target: .phone(phone.value))) }
                                    } label: {
                                        ContactCardValue(label: label(ContactLabelKind.phone.defaulting(phone.label)),
                                            value: contactPhoneDisplay(phone.value), accented: true,
                                            symbol: primary == .fax ? ContactAction.fax.symbol : "phone.fill")
                                    }.buttonStyle(.plain)
                                        .accessibilityLabel(label(ContactLabelKind.phone.defaulting(phone.label)) + ", " + contactPhoneDisplay(phone.value))
                                        .accessibilityIdentifier("saved-contact-phone-value-\(index)")
                                } else {
                                    ContactCardValue(label: label(ContactLabelKind.phone.defaulting(phone.label)), value: contactPhoneDisplay(phone.value))
                                        .accessibilityIdentifier("saved-contact-phone-value-\(index)")
                                }
                                if mode == .readOnly, presentation.number.hasMetadata {
                                    PhoneNumberMetadataView(presentation: presentation.number, includeCountry: true)
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                    }
                }
                ForEach(Array((details.emails ?? []).enumerated()), id: \.offset) { index, email in
                    Section {
                            if mode == .interactive, !hidden, let address = newMessageEmailAddress(email.value) {
                                Button {
                                    if current { choose(.init(action: .email, target: .email(address))) }
                                } label: {
                                    ContactCardValue(label: label(ContactLabelKind.email.defaulting(email.label)), value: email.value,
                                        accented: true, symbol: "envelope.fill")
                                }.buttonStyle(.plain).accessibilityLabel(label(ContactLabelKind.email.defaulting(email.label)) + ", " + email.value)
                                    .accessibilityIdentifier("saved-contact-email-value-\(index)")
                            } else {
                                ContactCardValue(label: label(ContactLabelKind.email.defaulting(email.label)), value: email.value)
                                    .accessibilityIdentifier("saved-contact-email-value-\(index)")
                            }
                    }
                }
                if let addresses = details.postalAddresses, !addresses.isEmpty {
                    ForEach(Array(addresses.enumerated()), id: \.offset) { _, address in
                        Section {
                            field(label(address.label), [address.street, address.sublocality, address.city,
                                address.subregion, address.region, address.postalCode, address.country]
                                .filter { !$0.isEmpty }.joined(separator: "\n"))
                        }
                    }
                }
            } else if current {
                Section {
                    if failed {
                        Text("Couldn’t load contact details. Try again.").foregroundStyle(.secondary)
                        Button("Try again", action: retry)
                    } else { ProgressView("Loading contact…") }
                }
            }
        }
    }

    @ViewBuilder private func field(_ label: String, _ value: String?, showLabel: Bool = true) -> some View {
        if let value, hasText(value) {
            ContactCardValue(label: showLabel ? label : "", value: value)
        }
    }
    private func hasText(_ value: String?) -> Bool {
        value.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    }
    private func channels(_ action: ContactAction, details: SavedContactDetails) -> [(offset: Int, element: SavedContactChannel)] {
        Array((action == .email ? details.emails ?? [] : details.phones ?? []).enumerated()).filter {
            if action == .email { return newMessageEmailAddress($0.element.value) != nil }
            guard action.isAvailable(in: state), pickedPhoneNumber($0.element.value) != nil else { return false }
            let presentation = SavedContactPhonePresentation($0.element)
            return (presentation.primaryActions + presentation.otherActions).contains(action)
        }
    }
    private func quickActions(_ details: SavedContactDetails) -> [ContactAction] {
        let phones = (details.phones ?? []).filter { state.showsPhone && pickedPhoneNumber($0.value) != nil }
            .map { SavedContactPhonePresentation($0) }
        let proposed = phones.flatMap(\.primaryActions) + (channels(.email, details: details).isEmpty ? [] : [.email]) +
            phones.flatMap(\.otherActions)
        return [.sms, .call, .email, .fax].filter { proposed.contains($0) && $0.isAvailable(in: state) }
    }
    private func chooseChannel(_ action: ContactAction, channel: SavedContactChannel) {
        guard current, mode == .interactive, !hidden else { return }
        if action == .email, let address = newMessageEmailAddress(channel.value) { choose(.init(action: .email, target: .email(address))) }
        else if action != .email, action.isAvailable(in: state) { choose(.init(action: action, target: .phone(channel.value))) }
    }
    private func actionIdentifier(_ action: ContactAction, index: Int) -> String {
        action == .email ? "saved-contact-use-email-\(index)" : "saved-contact-\(action.rawValue)-number-\(index)"
    }
    @ViewBuilder private func quickAction(_ action: ContactAction, details: SavedContactDetails) -> some View {
        let values = channels(action, details: details)
        if values.count == 1, let value = values.first {
            Button { chooseChannel(action, channel: value.element) } label: { ContactCardActionLabel(action: action) }
                .buttonStyle(.plain).accessibilityLabel(action.title)
                .accessibilityIdentifier(actionIdentifier(action, index: value.offset))
        } else {
            Menu {
                ForEach(values, id: \.offset) { value in
                    Button(label(value.element.label, fallback: action == .email ? "Email" : "Phone") + " " + value.element.value) { chooseChannel(action, channel: value.element) }
                        .accessibilityIdentifier(actionIdentifier(action, index: value.offset))
                }
            } label: { ContactCardActionLabel(action: action) }
                .accessibilityLabel(action.title).accessibilityIdentifier("saved-contact-\(action.rawValue)-choices")
        }
    }
    private func label(_ value: String, fallback: String = "") -> String {
        let rendered = CNLabeledValue<NSString>.localizedString(forLabel: value)
        return rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : rendered
    }
}

// The system Contacts header actions cannot route Basstok calls/messages.
// Keep those intents explicit while following its poster and circular actions.
private struct ContactCardCanvas: ViewModifier {
    @ViewBuilder func body(content: Self.Content) -> some View {
        if #available(iOS 26.0, *) {
            // The installed Contacts reference retains a coloured poster and
            // light labels in Light Appearance. Keep that contrast local to
            // the card; enclosing navigation and tabs retain their OS appearance.
            content
                .environment(\.colorScheme, .dark)
                .foregroundStyle(Color.primary).tint(Color.primary)
                .scrollContentBackground(.hidden)
                .background {
                    LinearGradient(colors: [Color(.systemGray2), Color(.systemIndigo).opacity(0.65)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                        .background(Color(.systemGray)).ignoresSafeArea()
                }
                .toolbarBackground(.hidden, for: .navigationBar)
                .toolbarColorScheme(.dark, for: .navigationBar)
        } else { content }
    }
}
private struct ContactCardRows: ViewModifier {
    @ViewBuilder func body(content: Self.Content) -> some View {
        if #available(iOS 26.0, *) { content.listRowBackground(Rectangle().fill(.ultraThinMaterial)) }
        else { content }
    }
}

// One typed dispatch for list/detail/editor;
// AvatarView renders pixels and MemberAvatar retains its assigned-photo owner.
struct SavedContactAvatar: View {
    @Environment(AppState.self) private var state
    @Environment(\.displayScale) private var displayScale
    let name: String
    let target: ContactTarget
    // nil asks for this exact saved record's current photo. Supplied absence
    // (including an editor's Remove Photo) is authoritative and never refetched.
    var photo: SavedContactPhoto? = nil
    let size: CGFloat
    var preview: CGImage? = nil
    var fallback: AvatarFallback = .initials
    var portraitName: SavedContactName? = nil
    let available: () -> Bool
    private struct Read: Equatable {
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let target: ContactTarget
        let photo: SavedContactPhoto?
        let revision: UInt64
        let active: Bool
    }
    private var reference: SavedContactReference? {
        if case .savedContact(let reference) = target { return reference }
        return nil
    }
    private var current: Bool {
        available() && state.privateContacts.canRead && (reference.map { $0.owner == state.currentMemberIdentity } ?? true)
    }
    private var readIdentity: Read {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            target: target, photo: photo, revision: photo == nil ? state.privateContacts.revision : 0, active: current)
    }
    private var retainedDetails: SavedContactDetails? {
        reference.flatMap { state.privateContacts.cachedSavedPrivateContact($0)?.contact.details }
    }
    private var selectedPhoto: SavedContactPhoto? { photo ?? retainedDetails?.photo }
    private var displayedImage: CGImage? {
        guard current else { return nil }
        return preview ?? reference.flatMap { state.privateContacts.cachedSavedContactAvatar($0, photo: selectedPhoto) }
    }
    private var displayedFallback: AvatarFallback {
        guard current else { return .initials }
        if photo != nil { return fallback }
        // The bundled default needs no remote read. Known exact organization
        // details retain initials, independently of the cosmetic name cue.
        return retainedDetails?.avatarFallback ?? fallback
    }
    private var portraitGuidance: String {
        guard let details = portraitName ?? retainedDetails?.name else {
            // A known saved record with no person name must not use its company
            // or endpoint display label as a cue. Provisional names stay local.
            return reference != nil && retainedDetails != nil ? "" : name
        }
        return [details.given, details.nickname].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }
    var body: some View {
        Group {
            if current, let owner = state.currentMemberIdentity,
               let member = target.avatarMember(currentMember: owner, verifiedNumber: state.verifiedPhoneNumber) {
                MemberAvatar(name: name, memberID: member.memberID, size: size, fallback: .illustrated)
            } else {
                AvatarView(name: name, identity: target.key, size: size,
                    image: displayedImage, fallback: displayedFallback, portraitName: portraitGuidance)
            }
        }
        .task(id: readIdentity) {
            let read = readIdentity
            guard current, let reference else { return }
            let selectedPhoto: SavedContactPhoto?
            if let photo {
                selectedPhoto = photo
            }
            else {
                guard let result = try? await state.privateContacts.savedPrivateContact(reference),
                      !Task.isCancelled, current, read == readIdentity, result.contact.id == reference.contactID else { return }
                selectedPhoto = result.contact.details.photo
            }
            guard !Task.isCancelled, current, read == readIdentity else { return }
            await state.privateContacts.loadSavedContactAvatar(reference, photo: selectedPhoto,
                maximumPixels: Int(min(1000, max(160, size * displayScale))))
        }
    }
}

private struct ContactCardActionLabel: View {
    let action: ContactAction
    @ScaledMetric(relativeTo: .body) private var glyphSize: CGFloat = 24
    @ViewBuilder var body: some View {
        let symbol = switch action {
        case .sms: "message.fill"
        case .call: "phone.fill"
        case .email: "envelope.fill"
        default: action.symbol
        }
        let glyph = Image(systemName: symbol)
            .font(.system(size: min(44, glyphSize), weight: .semibold))
            .frame(width: 62, height: 62)
        if #available(iOS 26.0, *) { glyph.foregroundStyle(.tint).glassEffect(.regular.interactive(), in: Circle()) }
        else { glyph.foregroundStyle(.tint).background(Color(.secondarySystemGroupedBackground), in: Circle()) }
    }
}

private extension ContactAction {
    @MainActor func isAvailable(in state: AppState) -> Bool {
        switch self {
        case .call: state.canPrepareTelephoneCall
        case .sms, .fax: state.showsPhone
        case .email, .basstokMessage: true
        }
    }
}

private struct PrivateContactActionView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let action: ContactAction
    let target: ContactTarget
    let scope: PersonalPresentation.Scope
    let available: () -> Bool
    @State private var number = ""
    @State private var callInfoPath: [KeypadCallInfo] = []

    private var current: Bool {
        state.privateContacts.canRead &&
            state.personalPresentationScope == scope && available() &&
            action.isAvailable(in: state)
    }

    private var activePhone: ForegroundPhone? {
        guard let phone = state.foregroundPhone,
              phone.call != nil || phone.outgoingNumber != nil || phone.message != nil || phone.cleanupFailed else { return nil }
        return phone
    }

    var body: some View {
        Group {
            if current {
                switch (action, target) {
                case (.call, .phone):
                    NavigationStack(path: $callInfoPath) {
                        Group {
                            if let phone = activePhone { ForegroundPhoneView(phone: phone) }
                            else { KeypadView(number: $number, showCallInfo: { callInfoPath.append($0) }) }
                        }
                        .navigationTitle(activePhone == nil ? localized("Keypad") : "")
                        .navigationBarTitleDisplayMode(activePhone == nil ? .large : .inline)
                        .navigationDestination(for: KeypadCallInfo.self) { KeypadCallInfoView(info: $0) }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(localized("Done")) { dismiss() }.accessibilityIdentifier("contact-call-close")
                            }
                        }
                    }
                case (.email, .email(let address)): MailboxComposeEntry(recipient: address)
                case (.sms, .phone(let number)):
                    NavigationStack { PersonalTextComposerView(recipient: number) }
                case (.fax, .phone(let number)): PrivatePhoneFaxComposer(number: number)
                default: Color.clear
                }
            } else { Color.clear }
        }
        .onAppear { if case .phone(let value) = target, current { number = value } }
        .onChange(of: current) { _, valid in if !valid { number = ""; dismiss() } }
        .onDisappear { number = "" }
    }
}
