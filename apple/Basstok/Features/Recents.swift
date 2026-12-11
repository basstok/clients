import Combine
import Contacts
import SwiftUI
import Synchronization
import UIKit

// These are presentation-only identities;
// a service receipt never becomes a Call or shares another service's owner.
enum PhoneActivityFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case calls, missed, fax, texts, recents
    var id: Self { self }
    var title: String {
        switch self {
        case .calls: localized("Calls")
        case .recents: localized("All activity")
        case .missed: localized("Missed calls")
        case .fax: localized("Fax")
        case .texts: localized("Text messages (SMS)")
        }
    }
    var symbol: String {
        switch self {
        case .calls: "phone"
        case .recents: "clock"
        case .missed: "phone.arrow.down.left"
        case .fax: "faxmachine"
        case .texts: "phone.bubble"
        }
    }
    var includesCalls: Bool { self == .calls || self == .missed || self == .recents }
    var includesTexts: Bool { self == .recents || self == .texts }
    var includesFaxes: Bool { self == .recents || self == .fax }
    var emptyTitle: String {
        switch self {
        case .calls: localized("No calls yet")
        case .recents: localized("No recent activity")
        case .missed: localized("No missed calls")
        case .fax: localized("No faxes yet")
        case .texts: localized("No SMS yet")
        }
    }
}

enum PhoneActivity: Identifiable, Sendable {
    enum Identity: Hashable, Sendable {
        case call(String), text(String), fax(String)
        var key: String {
            switch self {
            case let .call(id): "call:" + id
            case let .text(id): "text:" + id
            case let .fax(id): "fax:" + id
            }
        }
    }
    case call(RecentCall), text(ExternalSMSRecord), fax(PrivatePhoneFax)
    var id: Identity {
        switch self {
        case let .call(value): .call(value.id)
        case let .text(value): .text(value.id)
        case let .fax(value): .fax(value.id)
        }
    }
    var date: Date? {
        switch self {
        case let .call(.phone(value)): value.date
        case let .call(.basstok(value)): value.date
        case let .text(value): value.createdAt.basstokDate
        case let .fax(value): value.createdAt.basstokDate
        }
    }
    var peerNumber: String? {
        switch self {
        case let .call(.phone(value)): return value.callbackNumber
        case .call(.basstok): return nil
        case let .text(value):
            let number = value.sms.direction == .incoming ? value.sms.from : value.sms.to
            return PhoneCall.validNumber(number) ? number : nil
        case let .fax(value):
            return PrivatePhoneFax.endpointNumber(value.fax.direction == .incoming ? value.fax.from : value.fax.to)
        }
    }
    static func chronological(calls: [RecentCall], texts: [ExternalSMSRecord], faxes: [PrivatePhoneFax],
                              filter: PhoneActivityFilter) -> [Self] {
        var rows: [Self] = []
        if filter.includesCalls {
            rows.append(contentsOf: calls.lazy.filter { filter != .missed || $0.isMissed }.map(Self.call))
        }
        if filter.includesTexts { rows += texts.map(Self.text) }
        if filter.includesFaxes { rows += faxes.map(Self.fax) }
        // Parse timestamps once, rather than once per sort comparison.
        let dated: [(activity: Self, time: Date)] = rows.map { row in
            (row, row.date ?? Date.distantPast)
        }
        let ordered = dated.sorted { left, right in
            if left.time != right.time { return left.time > right.time }
            return left.activity.id.key < right.activity.id.key
        }
        return ordered.map { $0.activity }
    }
}

extension AppState {
    var phoneActivityPrivateScope: PrivatePhoneScope? {
        guard !phoneVerificationRequired, !accountAddressUnavailable else { return nil }
        return PrivatePhoneScope(state: self)
    }
    // The admitted Phone owner can read existing private receipts independently
    // of sending readiness. In a community, retain the existing explicit Phone
    // rail availability; these are still Member-owned receipts, not shared Chats.
    var showsPrivatePhoneActivity: Bool {
        phoneActivityPrivateScope != nil && (!isCommunityContext || showsPhone)
    }
}

// One bounded, disposable first page and its exact contact read owners. Both
// survive native view reconstruction, not an Account/Member/privacy change.
@MainActor @Observable
final class CallHistoryPresentation {
    struct ContactRead: Equatable {
        let context: RecipientSearch.Context
        let revision: Int
        let entry: Int
        let active: Bool
    }
    private var scope: PersonalPresentation.Scope?
    private var snapshot: CallHistoryPage?
    private var names: [String: RecentsContactName] = [:]
    // Typing a new destination shares a cached Recents hit or reuses this one dial slot.
    private let dialName = RecentsContactName()
    private(set) var contactRefreshRevision = 0
    private(set) var pendingTelephoneDial: UUID?
    let texts = PhoneHistoryWindow<ExternalSMSRecord>()
    let faxes = PhoneHistoryWindow<PrivatePhoneFax>()

    func matches(_ current: PersonalPresentation.Scope) -> Bool {
        scope?.matchesAccountRead(current) == true
    }

    func page(in scope: PersonalPresentation.Scope) -> CallHistoryPage? {
        matches(scope) ? snapshot : nil
    }

    func bind(_ scope: PersonalPresentation.Scope) {
        if !matches(scope) { clear() }
        self.scope = scope
    }

    // One explicit Recents telephone action, across both list rows and call
    // details. No second row can race a pending preview or alternate choice.
    func beginTelephoneDial(in scope: PersonalPresentation.Scope) -> UUID? {
        guard matches(scope), pendingTelephoneDial == nil else { return nil }
        let identity = UUID()
        pendingTelephoneDial = identity
        return identity
    }

    func finishTelephoneDial(_ identity: UUID) {
        if pendingTelephoneDial == identity { pendingTelephoneDial = nil }
    }

    func store(_ page: CallHistoryPage, scope: PersonalPresentation.Scope) {
        bind(scope)
        snapshot = page
        pruneNames(keeping: page.items, scope: scope)
    }

    func clearCallPage(in scope: PersonalPresentation.Scope) {
        guard matches(scope) else { return }
        snapshot = nil
        pruneNames(keeping: [], scope: scope)
    }

    // nil means no complete known basis for entry, false includes any
    // visible activity or continuation, not merely a nonempty call page.
    func entryEmpty(in scope: PersonalPresentation.Scope, privateScope: PrivatePhoneScope?,
                    includesTexts: Bool, includesFaxes: Bool) -> Bool? {
        guard matches(scope) else { return nil }
        let textKnown = !includesTexts || (texts.loaded && texts.scope?.matchesRead(privateScope) == true)
        let faxKnown = !includesFaxes || (faxes.loaded && faxes.scope?.matchesRead(privateScope) == true)
        if let snapshot, !snapshot.items.isEmpty || snapshot.nextCursor != nil { return false }
        if includesTexts, textKnown, !texts.items(in: privateScope).isEmpty || texts.nextBefore != nil { return false }
        if includesFaxes, faxKnown, !faxes.items(in: privateScope).isEmpty || faxes.nextBefore != nil { return false }
        return snapshot != nil && textKnown && faxKnown ? true : nil
    }

    func displayedContact(in requested: ContactRead) -> ContactDirectoryEntry? {
        guard matches(requested.context.scope) else { return nil }
        return names[requested.context.query]?.displayedContact(in: requested) ?? dialName.displayedContact(in: requested)
    }


    func readName(_ requested: ContactRead, stillCurrent: @escaping @MainActor () -> Bool,
                  read: @escaping @MainActor (String, String?, Int) async throws -> ContactDirectoryPage) async {
        let number = requested.context.query
        guard !Task.isCancelled, requested.active, matches(requested.context.scope),
              requested.context.kind == .call, PhoneCall.validNumber(number), stillCurrent() else { return }
        guard let name = names[number] ?? (names.count < 1000 ? RecentsContactName() : nil) else { return }
        if names[number] == nil { names[number] = name }
        await name.load(requested, stillCurrent: stillCurrent, read: read)
    }

    func readDialName(_ requested: ContactRead, in state: AppState, stillCurrent: @escaping @MainActor () -> Bool) async {
        guard requested.active, stillCurrent(), state.privateContacts.canRead,
              requested.context.scope.matchesAccountRead(state.personalPresentationScope),
              PhoneCall.validNumber(requested.context.query), requested.context.query != state.verifiedPhoneNumber else { return }
        bind(state.personalPresentationScope)
        let name = names[requested.context.query] ?? dialName
        await name.load(requested, stillCurrent: stillCurrent) { query, cursor, limit in
            try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients,
                limit: limit, exactPhone: true)
        }
    }

    private(set) var carrierHistoryRevision: UInt64 = 0
    private(set) var nativeCallRevision: UInt64 = 0

    func carrierHistoryChanged() { carrierHistoryRevision &+= 1 }
    func nativeCallsChanged() { nativeCallRevision &+= 1 }

    func refreshContactNames() { contactRefreshRevision &+= 1 }

    func pruneNames(keeping calls: [RecentCall], scope: PersonalPresentation.Scope) {
        guard matches(scope) else { return }
        let retained = Set(calls.map(PhoneActivity.call).compactMap(\.peerNumber) +
            texts.items(in: texts.scope).map(PhoneActivity.text).compactMap(\.peerNumber) +
            faxes.items(in: faxes.scope).map(PhoneActivity.fax).compactMap(\.peerNumber))
        for number in names.keys.filter({ !retained.contains($0) }) {
            names.removeValue(forKey: number)?.clear()
        }
    }

    func clearNames(in scope: PersonalPresentation.Scope) {
        if matches(scope) { clearNames() }
    }

    func retireContact(_ reference: SavedContactReference) {
        dialName.retire(reference)
        for name in names.values { name.retire(reference) }
    }

    private func clearNames() {
        dialName.clear()
        for name in names.values { name.clear() }
        names = [:]
    }

    func clear(in scope: PersonalPresentation.Scope) {
        if matches(scope) { clear() }
    }

    func clear() { scope = nil; snapshot = nil; pendingTelephoneDial = nil; texts.clear(); faxes.clear(); clearNames() }


    // Recall only a number. History never supplies permission to place a call.
    @MainActor func lastDialedNumber(in scope: PersonalPresentation.Scope,
                                     load: (String?) async throws -> CallHistoryPage) async throws -> String? {
        var page = page(in: scope)
        if page == nil { page = try await load(nil) }
        while let current = page {
            try Task.checkCancellation()
            for case let .phone(value) in current.items where value.call.direction == .outgoing {
                if let number = value.callbackNumber { return number }
            }
            guard let cursor = current.nextCursor else { return nil }
            page = try await load(cursor)
        }
        return nil
    }
}


@MainActor @Observable
private final class RecentsContactName {
    private nonisolated static let pageLimit = 50
    private struct Traversal {
        var contribution: ContactDirectoryEntry?
        var cursor: String?
        private var checkpoint: String?
        private var checkpointInterval = 1
        private var distance = 0

        mutating func append(_ page: ContactDirectoryPage, number: String) throws {
            guard page.items.count <= RecentsContactName.pageLimit else { throw BasstokTransportError.invalidResponse }
            if let next = page.nextCursor {
                // Brent's cycle detection needs one saved cursor even when a
                // legacy directory takes many pages to finish an exact read.
                guard !next.isEmpty, next.utf8.count <= 4096, next != cursor, next != checkpoint else {
                    throw BasstokTransportError.invalidResponse
                }
                if distance == checkpointInterval {
                    checkpoint = next
                    checkpointInterval += min(checkpointInterval, Int.max - checkpointInterval)
                    distance = 0
                }
                distance += 1
            }
            for entry in page.items where entry.target == .phone(number) {
                contribution = try contribution?.merging(entry) ?? entry
            }
            cursor = page.nextCursor
        }
    }

    private final class Cancellation: Sendable {
        let cancelled = Mutex(false)
    }

    private struct Demand {
        let cancellation: Cancellation
        let stillCurrent: @MainActor () -> Bool
        let completion: CheckedContinuation<Void, Never>
    }

    private enum Status: Equatable {
        case unfinished, settled, failed(entry: Int)
    }

    private var request: CallHistoryPresentation.ContactRead?
    private var contact: ContactDirectoryEntry?
    private var traversal = Traversal()
    private var status = Status.unfinished
    private var operation: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var demands: [UUID: Demand] = [:]

    func displayedContact(in requested: CallHistoryPresentation.ContactRead) -> ContactDirectoryEntry? {
        request?.context.matchesExactCallPresentation(requested.context) == true ? contact : nil
    }


    func load(_ requested: CallHistoryPresentation.ContactRead, stillCurrent: @escaping @MainActor () -> Bool,
              read: @escaping @MainActor (String, String?, Int) async throws -> ContactDirectoryPage) async {
        let sameAccess = request?.context.matchesExactCallPresentation(requested.context) == true
        if !sameAccess || request?.revision != requested.revision {
            stop()
            // A suspended legacy page can finish its original exact-number proof on foreground.
            if !sameAccess { contact = nil; traversal = Traversal() }
            status = .unfinished
        }
        guard status != .settled, status != .failed(entry: requested.entry) else { return }
        request = requested
        status = .unfinished
        let id = UUID()
        let cancellation = Cancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { completion in
                guard !cancellation.cancelled.withLock({ $0 }) else { completion.resume(); return }
                demands[id] = .init(cancellation: cancellation, stillCurrent: stillCurrent, completion: completion)
                if operation == nil {
                    let operationID = UUID()
                    let number = requested.context.query
                    operation = (operationID, Task { await run(operationID, number: number, read: read) })
                }
            }
        } onCancel: {
            cancellation.cancelled.withLock { $0 = true }
            Task { @MainActor in self.cancelDemand(id) }
        }
    }

    private var hasCurrentDemand: Bool {
        demands.values.contains { !$0.cancellation.cancelled.withLock({ $0 }) && $0.stillCurrent() }
    }

    private func cancelDemand(_ id: UUID) {
        guard let demand = demands.removeValue(forKey: id) else { return }
        demand.completion.resume()
        if !hasCurrentDemand { stop() }
    }

    private func stop() {
        operation?.task.cancel()
        finish()
    }

    private func finish() {
        operation = nil
        let finished = demands.values
        demands.removeAll()
        for demand in finished { demand.completion.resume() }
    }

    private func run(_ id: UUID, number: String,
                     read: @MainActor (String, String?, Int) async throws -> ContactDirectoryPage) async {
        defer { if operation?.id == id { finish() } }
        func current() -> Bool { !Task.isCancelled && operation?.id == id && hasCurrentDemand }
        while current() {
            do {
                let cursor = traversal.cursor
                let page = try await readPhoneHistoryWithContentionRetry(stillCurrent: current) {
                    try await read(number, cursor, Self.pageLimit)
                }
                guard current() else { return }
                try traversal.append(page, number: number)
                if traversal.cursor == nil {
                    let exact = traversal.contribution
                    contact = exact?.name.source == .ambiguous ? nil : exact
                    traversal = Traversal()
                    status = .settled
                    return
                }
            } catch {
                guard current() else { return }
                if let request { status = .failed(entry: request.entry) }
                if !isTemporaryPhoneReadFailure(error) { traversal = Traversal() }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                    contact = nil
                    status = .settled
                }
                return
            }
            await Task.yield()
        }
    }

    func retire(_ reference: SavedContactReference) {
        if contact?.name.source.savedReference == reference || traversal.contribution?.name.source.savedReference == reference {
            clear()
        }
    }

    func clear() {
        stop()
        request = nil
        contact = nil
        traversal = Traversal()
        status = .unfinished
    }
}



struct RecentCallsView<Keypad: View, Compose: View, CompactRecents: View>: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var calls: [RecentCall] = []
    @State private var presentedScope: PersonalPresentation.Scope?
    @Binding var path: [PhoneToolsView.Destination]
    let history: CallHistoryPresentation
    let showsColumns: Bool
    let canOpenKeypad: Bool
    private let keypad: () -> Keypad
    private let compose: () -> Compose
    private let compactRecents: (AnyView) -> CompactRecents
    var entryRevision = 0
    var navigationEntry = 0
    var composeRevision = 0
    var resolvingEntry = false
    var cachedPage: CallHistoryPage? = nil
    var historyLoaded: (Int, Bool, Bool) -> Void = { _, _, _ in }
    var historyFailed: (Int) -> Void = { _ in }
    @State private var filter = PhoneActivityFilter.calls
    @State private var query = ""
    @State private var searchPresented = false
    @State private var revision = 0
    @State private var loading = true
    @State private var loaded = false
    @State private var failed = false
    @State private var nextCursor: String?
    @State private var activityLoad: Task<Void, Never>?
    @State private var loadingEarlier = false
    @State private var earlierFailed = false
    @State private var discardedNewerCalls = false
    @State private var historyLoadID = UUID()

    init(path: Binding<[PhoneToolsView.Destination]>, history: CallHistoryPresentation, scope: PersonalPresentation.Scope,
         entryRevision: Int = 0, navigationEntry: Int = 0, composeRevision: Int = 0,
         resolvingEntry: Bool = false, cachedPage: CallHistoryPage? = nil,
         showsColumns: Bool, canOpenKeypad: Bool,
         @ViewBuilder keypad: @escaping () -> Keypad, @ViewBuilder compose: @escaping () -> Compose,
         @ViewBuilder compactRecents: @escaping (AnyView) -> CompactRecents,
         historyLoaded: @escaping (Int, Bool, Bool) -> Void = { _, _, _ in },
         historyFailed: @escaping (Int) -> Void = { _ in }) {
        _path = path
        self.history = history
        self.showsColumns = showsColumns
        self.canOpenKeypad = canOpenKeypad
        self.keypad = keypad
        self.compose = compose
        self.compactRecents = compactRecents
        self.entryRevision = entryRevision
        self.navigationEntry = navigationEntry
        self.composeRevision = composeRevision
        self.resolvingEntry = resolvingEntry
        self.cachedPage = cachedPage
        self.historyLoaded = historyLoaded
        self.historyFailed = historyFailed
        _calls = State(initialValue: cachedPage?.items ?? [])
        _presentedScope = State(initialValue: history.matches(scope) ? scope : nil)
        _nextCursor = State(initialValue: cachedPage?.nextCursor)
        _loading = State(initialValue: cachedPage == nil)
        _loaded = State(initialValue: cachedPage != nil)
    }

    private var selectedActivity: PhoneActivity.Identity? { path.first?.activity }

    private var rowsCurrent: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && !state.accountAddressUnavailable &&
            !state.phoneVerificationRequired && presentedScope?.matchesAccountRead(state.personalPresentationScope) == true &&
            history.matches(state.personalPresentationScope)
    }

    private var privateScope: PrivatePhoneScope? { state.phoneActivityPrivateScope }
    private var texts: [ExternalSMSRecord] {
        state.showsPrivatePhoneActivity ? history.texts.items(in: privateScope) : []
    }
    private var faxes: [PrivatePhoneFax] {
        state.showsPrivatePhoneActivity ? history.faxes.items(in: privateScope) : []
    }
    private var selectedTexts: Bool { filter.includesTexts && state.showsPrivatePhoneActivity }
    private var selectedFaxes: Bool { filter.includesFaxes && state.showsPrivatePhoneActivity }
    private var selectedLoaded: Bool {
        (!filter.includesCalls || loaded) &&
            (!selectedTexts || (history.texts.loaded && history.texts.scope?.matchesRead(privateScope) == true)) &&
            (!selectedFaxes || (history.faxes.loaded && history.faxes.scope?.matchesRead(privateScope) == true))
    }
    private var selectedInitialFailed: Bool {
        (filter.includesCalls && failed) ||
            (selectedTexts && history.texts.failed && !history.texts.retryEarlier) ||
            (selectedFaxes && history.faxes.failed && !history.faxes.retryEarlier)
    }
    private var selectedFailed: Bool { selectedInitialFailed || selectedEarlierFailed }
    private var selectedEarlierFailed: Bool {
        (filter.includesCalls && earlierFailed) ||
            (selectedTexts && history.texts.retryEarlier) || (selectedFaxes && history.faxes.retryEarlier)
    }
    private var selectedHasMore: Bool {
        (filter.includesCalls && nextCursor != nil) ||
            (selectedTexts && history.texts.nextBefore != nil) || (selectedFaxes && history.faxes.nextBefore != nil)
    }
    private var selectedDiscardedNewer: Bool {
        (filter.includesCalls && discardedNewerCalls) ||
            (selectedTexts && history.texts.hasDiscardedNewer) || (selectedFaxes && history.faxes.hasDiscardedNewer)
    }

    private var directFilters: [PhoneActivityFilter] {
        showsColumns && state.showsPrivatePhoneActivity ? [.texts, .fax] : []
    }

    private var menuFilters: [PhoneActivityFilter] {
        PhoneActivityFilter.allCases.filter { choice in
            (choice == .calls || choice == .missed || state.showsPrivatePhoneActivity) && !directFilters.contains(choice)
        }
    }

    private var visible: [PhoneActivity] {
        guard rowsCurrent else { return [] }
        return PhoneActivity.chronological(calls: calls, texts: texts, faxes: faxes, filter: filter).filter { row in
            if query.isEmpty { return true }
            switch row {
            case let .call(call):
                if title(call).localizedStandardContains(query) { return true }
                if case let .phone(phone) = call { return phone.call.remoteAddress.localizedStandardContains(query) }
                return false
            case let .text(text):
                let peer = text.sms.direction == .incoming ? text.sms.from : text.sms.to
                return peer.localizedStandardContains(query) || text.sms.text.localizedStandardContains(query) ||
                    peerTitle(number: row.peerNumber, fallback: peer).localizedStandardContains(query)
            case let .fax(fax):
                let peer = fax.fax.direction == .incoming ? fax.fax.from : fax.fax.to
                return peer.localizedStandardContains(query) || peerTitle(number: row.peerNumber, fallback: peer).localizedStandardContains(query)
            }
        }
    }

    @ViewBuilder private var emptyHistory: some View {
        if query.isEmpty { EmptyCollectionView(title: filter.emptyTitle, systemImage: filter.symbol) }
        else { ContentUnavailableView.search(text: query) }
    }

    // Wide Recents exposes the two
    // authorized service scopes in the sidebar beside the open detail.
    private func serviceFilter(_ choice: PhoneActivityFilter) -> some View {
        Button { filter = choice } label: {
            SwiftUI.Label(choice.title, systemImage: choice.symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("phone-recents-scope-" + choice.rawValue)
        .accessibilityAddTraits(filter == choice ? .isSelected : [])
        .listRowBackground(filter == choice ? Color(uiColor: .secondarySystemFill) : nil)
    }

    private var recents: some View {
        // Observe foreground, access and refresh here so retained List rows receive new demand.
        let contactDemand = contactRead(nil)
        // Filtering restarts the list. Its implicit deselection must not close
        // the exact receipt that the person already opened in the detail.
        let selection: Binding<PhoneActivity.Identity?>? = showsColumns ? Binding(
            get: { selectedActivity },
            set: { identity in if let identity { openActivity(identity) } }
        ) : nil
        let visible = self.visible
        let empty = selectedLoaded && rowsCurrent && visible.isEmpty && !selectedHasMore && !selectedFailed
        let directFilters = self.directFilters
        return Group {
            if resolvingEntry && loading && visible.isEmpty && !selectedLoaded {
                ProgressView().accessibilityIdentifier("phone-history-loading")
            } else {
                let rows = List(selection: selection) {
                    if !directFilters.isEmpty {
                        Section { ForEach(directFilters) { serviceFilter($0) } }
                    }
                    if loading && !selectedLoaded && visible.isEmpty {
                        ProgressView().accessibilityLabel(localized("Loading"))
                            .accessibilityIdentifier("phone-history-loading")
                    }
                    if selectedInitialFailed && !selectedLoaded && visible.isEmpty {
                        ContentUnavailableView {
                            SwiftUI.Label(localized("Couldn’t load activity"), systemImage: filter.symbol)
                        } actions: {
                            Button(localized("Try again")) { Task { await load(retryFailedOnly: true) } }
                                .disabled(loading || loadingEarlier).accessibilityIdentifier("phone-history-retry")
                        }
                        .listRowSeparator(.hidden)
                    }
                    if selectedDiscardedNewer {
                        Button(localized("Show newest")) { Task { await load() } }
                            .disabled(loading).accessibilityIdentifier("phone-history-newest")
                    }
                    Section {
                        if !directFilters.isEmpty && empty {
                            emptyHistory.listRowSeparator(.hidden).listRowBackground(Color.clear)
                        }
                        ForEach(visible) { row in
                            let requested = contactDemand.forNumber(row.peerNumber)
                            Group {
                                switch row {
                                case let .call(call): recentRow(call)
                                case .text, .fax: serviceRow(row)
                                }
                            }
                            .tag(row.id)
                            .task(id: requested) { await loadName(requested) }
                        }
                    } header: {
                        if !directFilters.contains(filter) {
                            Text(filter.title)
                                .font(.title2.bold()).foregroundStyle(Color.primary)
                                .textCase(nil).accessibilityAddTraits(.isHeader)
                        }
                    }
                    if selectedInitialFailed && (selectedLoaded || !visible.isEmpty) {
                        Section {
                            Text(localized("Couldn’t load activity")).foregroundStyle(.secondary)
                            Button(localized("Try again")) { Task { await load(retryFailedOnly: true) } }
                                .disabled(loading || loadingEarlier).accessibilityIdentifier("phone-history-retry")
                        }
                    }
                    if selectedHasMore, !loading {
                        if visible.isEmpty {
                            Text(localized("More activity may be available.")).foregroundStyle(.secondary)
                        }
                        if loadingEarlier {
                            ProgressView().accessibilityLabel(localized("Loading"))
                        } else {
                            Button(localized(selectedEarlierFailed ? "Try again" : "Load more")) { loadEarlier() }
                                .accessibilityIdentifier("phone-history-more")
                        }
                    }
                }
                Group {
                    if showsColumns { rows.listStyle(.sidebar) }
                    else { rows.listStyle(.plain) }
                }
                // A deliberate filter starts at its newest visible row. The
                // independent same-owner history windows stay mounted.
                .id(filter)
                .accessibilityIdentifier("phone-recents-list")
                .overlay {
                    if directFilters.isEmpty && empty { emptyHistory }
                }
                .modifier(CollapsedListSearch(text: $query, isPresented: $searchPresented,
                    enabled: state.selectedTab == .phone && (showsColumns || path.isEmpty), entry: state.phoneNavigationRevision))
                .accessibilityAction(named: Text(localized("Search"))) { searchPresented = true }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: query) { _, value in query = String(value.prefix(128)) }
                .refreshable {
                    history.refreshContactNames()
                    await load()
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            if directFilters.isEmpty {
                                Picker(localized("Filter"), selection: $filter) {
                                    ForEach(menuFilters) { choice in
                                        SwiftUI.Label(choice.title, systemImage: choice.symbol).tag(choice)
                                    }
                                }
                            } else {
                                ForEach(menuFilters) { choice in
                                    Button { filter = choice } label: {
                                        SwiftUI.Label(choice.title, systemImage: filter == choice ? "checkmark" : choice.symbol)
                                    }
                                    .accessibilityAddTraits(filter == choice ? .isSelected : [])
                                }
                            }
                        } label: {
                            SwiftUI.Label(localized("Filter"), systemImage: "line.3.horizontal.decrease")
                        }
                        .accessibilityIdentifier("recents-filter")
                        .accessibilityValue(filter.title)
                    }
                }
            }
        }
    }

    // Both layouts read the same Recents state and the same typed activity.
    // A compact push becomes the root of the wide detail stack.
    private var columns: some View {
        NavigationSplitView {
            recents
                .navigationTitle(localized("Phone"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .primaryAction) { compose() } }
                .navigationSplitViewColumnWidth(min: 300, ideal: 420, max: 460)
        } detail: {
            if let selectedActivity {
                NavigationStack {
                    activityDetail(selectedActivity)
                        .toolbar {
                            if canOpenKeypad {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("Keypad", systemImage: "circle.grid.3x3.fill") { path = [] }
                                        .accessibilityIdentifier("phone-keypad-open")
                                }
                            }
                        }
                }
                .id(selectedActivity)
            } else if canOpenKeypad {
                // A compact Keypad is pushed. In the detail column it is
                // already the root, with only its child routes in the stack.
                let keypadPath = Binding(get: { path.first == .keypad ? Array(path.dropFirst()) : path },
                    set: { if selectedActivity == nil { path = $0 } })
                NavigationStack(path: keypadPath) {
                    keypad().navigationDestination(for: PhoneToolsView.Destination.self, destination: destination)
                }
            } else {
                ContentUnavailableView(localized("Phone"), systemImage: "phone")
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var compact: some View {
        NavigationStack(path: $path) {
            compactRecents(AnyView(recents))
                .navigationDestination(for: PhoneToolsView.Destination.self, destination: destination)
        }
    }

    @ViewBuilder private func destination(_ route: PhoneToolsView.Destination) -> some View {
        switch route {
        case .keypad: keypad()
        case .callInfo(let info): KeypadCallInfoView(info: info)
        case .activity(let identity): activityDetail(identity)
        }
    }

    var body: some View {
        Group {
            if showsColumns { columns } else { compact }
        }
        .task(id: "\(state.sessionAuthorizationContextID)-\(history.carrierHistoryRevision)-\(history.nativeCallRevision)-\(revision)-\(composeRevision)-\(entryRevision)-\(state.selectedTab == .phone)") {
            if entryRevision > 0, state.selectedTab == .phone {
                if let cachedPage, calls.isEmpty {
                    calls = cachedPage.items; nextCursor = cachedPage.nextCursor; loaded = true; loading = false
                    presentedScope = state.personalPresentationScope
                }
                await load(explicitlyRequested: false)
            } else { suspendReads() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revision &+= 1; history.refreshContactNames() }
            else if phase == .background { suspendReads() }
        }
        .onChange(of: state.phoneNavigationRevision) {
            searchPresented = false
            query = ""
        }
        .onChange(of: entryRevision) { _, _ in
            // PhoneToolsView has already chosen the path for this entry.
            filter = .calls; query = ""
        }
        .onChange(of: filter) { _, _ in
            query = ""
            if loadingEarlier { suspendReads() }
            if selectedDiscardedNewer { Task { await load() } }
        }
        .onChange(of: state.showsPrivatePhoneActivity) { _, available in
            guard !available else { return }
            switch selectedActivity {
            case .some(.text), .some(.fax): path = []
            default: break
            }
            if filter != .calls && filter != .missed { filter = .calls }
        }
        .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in
                history.refreshContactNames()
            }
        .onChange(of: state.privateContacts.canRead) { _, allowed in
            if !allowed { history.clearNames(in: state.personalPresentationScope) }
        }
        .onChange(of: state.personalPresentationScope) { previous, current in
            guard !previous.matchesAccountRead(current) else { return }
            clear()
            revision &+= 1
        }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { clear() }
        }
        .onChange(of: state.accountAddressUnavailable) { _, unavailable in
            if unavailable { clear() }
        }
        .onChange(of: state.phoneVerificationRequired) { _, required in
            if required { clear() }
        }
        .onDisappear {
            suspendReads()
            if !state.isAuthenticated || state.accountPresentationUnavailable { clear() }
        }
    }

    private func openActivity(_ identity: PhoneActivity.Identity) {
        if identity != selectedActivity { path = [.activity(identity)] }
    }

    @ViewBuilder private func activityDetail(_ identity: PhoneActivity.Identity) -> some View {
        if rowsCurrent, let accountID = state.connection?.accountID {
            switch identity {
            case let .call(id):
                if let call = calls.first(where: { $0.id == id }) {
                    switch call {
                    case let .phone(phone):
                        RecentPhoneCallDetail(call: phone, name: phoneTitle(phone), sourceAccountID: accountID,
                            avatarTarget: phoneAvatarTarget(phone), continuesRecentsIntent: true)
                    case let .basstok(value):
                        RecentBasstokCallDetail(value: value, sourceAccountID: accountID, runtime: state.callRuntime)
                    }
                } else { ContentUnavailableView(localized("Call unavailable"), systemImage: "phone") }
            case let .text(id):
                if state.showsPrivatePhoneActivity { PersonalTextReceiptView(recordID: id, embedded: true) }
                else { ContentUnavailableView(localized("SMS unavailable"), systemImage: "phone.bubble") }
            case let .fax(id):
                if state.showsPrivatePhoneActivity { PrivatePhoneFaxReceiptView(recordID: id) }
                else { ContentUnavailableView(localized("Fax is unavailable"), systemImage: "doc") }
            }
        } else { ContentUnavailableView(localized("Account unavailable"), systemImage: "phone") }
    }

    // Apple Phone's Unified list: the identity opens details; the separate
    // circular control is the only call action. Both keep the exact typed call.
    @ViewBuilder private func recentRow(_ call: RecentCall) -> some View {
        HStack(spacing: 8) {
            Button { openActivity(.call(call.id)) } label: {
                switch call {
                case .phone(let phone):
                    RecentCallIdentity(name: phoneTitle(phone), summary: phoneSummary(phone),
                        direction: phone.call.direction == .incoming ? "arrow.down.left" : "arrow.up.right",
                        date: phone.date, missed: phone.isMissed, id: call.id) {
                        if let target = phoneAvatarTarget(phone) {
                            SavedContactAvatar(name: phoneTitle(phone), target: target, size: AvatarLayout.listSize, fallback: .initials,
                                available: { state.privateContacts.canRead })
                                .accessibilityIdentifier("recent-call-avatar-" + phone.id)
                        } else {
                            Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                                .frame(width: AvatarLayout.listSize, height: AvatarLayout.listSize)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityValue(phone.outcome)
                case .basstok(let value):
                    RecentCallIdentity(name: value.title(excluding: state.currentMemberIdentity), summary: basstokSummary(value),
                        direction: value.call.startedBy == state.currentMemberIdentity ? "arrow.up.right" : "arrow.down.left",
                        date: value.date, missed: false, id: call.id) {
                        let participants = value.call.participants.filter { $0.member != state.currentMemberIdentity }
                        if participants.count == 1, let person = participants.first {
                            SavedContactAvatar(name: person.displayName, target: .member(person.member), size: AvatarLayout.listSize,
                                available: { state.privateContacts.canRead })
                        } else {
                            Image(systemName: "person.2.fill").foregroundStyle(.secondary)
                                .frame(width: AvatarLayout.listSize, height: AvatarLayout.listSize)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityValue(value.outcome)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("recent-call-" + call.id)
            if let accountID = state.connection?.accountID {
                switch call {
                case .phone(let phone):
                    RecentPhoneCallAction(call: phone, name: phoneTitle(phone), sourceAccountID: accountID,
                        inList: true, continuesRecentsIntent: true)
                case .basstok(let value):
                    RecentBasstokCallAction(value: value, sourceAccountID: accountID, runtime: state.callRuntime, inList: true)
                }
            }
        }
        .padding(.vertical, 4)
        .alignmentGuide(.listRowSeparatorLeading) { _ in AvatarLayout.listSize + 12 }
    }

    @ViewBuilder private func serviceRow(_ row: PhoneActivity) -> some View {
        let number = row.peerNumber
        switch row {
        case let .text(record):
            let incoming = record.sms.direction == .incoming
            let peer = incoming ? record.sms.from : record.sms.to
            let name = peerTitle(number: number, fallback: PhoneCall.validNumber(peer) ? PhoneCall.displayNumber(peer) : peer)
            receiptRow(row, name: name, summary: localized(incoming ? "Incoming SMS" : "Outgoing SMS"),
                       detail: filter == .texts ? record.sms.text : nil,
                       incoming: incoming, identifier: "phone-text-" + record.id)
        case let .fax(receipt):
            let incoming = receipt.fax.direction == .incoming
            let fallback = PrivatePhoneFax.endpointText(incoming ? receipt.fax.from : receipt.fax.to)
            let name = peerTitle(number: number, fallback: fallback)
            receiptRow(row, name: name, summary: localized(incoming ? "Incoming fax" : "Outgoing fax") +
                       (filter == .fax ? "" : " · " + receipt.pageCountText),
                       detail: filter == .fax ? receipt.pageCountText + " · " + receipt.statusText : nil,
                       incoming: incoming, identifier: "private-fax-" + receipt.id)
        case .call: EmptyView()
        }
    }

    private func receiptRow(_ row: PhoneActivity, name: String, summary: String, detail: String?, incoming: Bool,
                            identifier: String) -> some View {
        Button { openActivity(row.id) } label: {
            HStack(spacing: 8) {
                RecentCallIdentity(name: name, summary: summary,
                    direction: incoming ? "arrow.down.left" : "arrow.up.right",
                    date: row.date, missed: false, id: row.id.key, detail: detail) {
                    if let target = peerAvatarTarget(row.peerNumber) {
                        SavedContactAvatar(name: name, target: target, size: AvatarLayout.listSize, fallback: .initials,
                            available: { state.privateContacts.canRead })
                            .accessibilityIdentifier("recent-activity-avatar-" + row.id.key)
                    } else {
                        Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                            .frame(width: AvatarLayout.listSize, height: AvatarLayout.listSize).accessibilityHidden(true)
                    }
                }
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).frame(width: 44).accessibilityHidden(true)
            }
            .padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(summary)
        .alignmentGuide(.listRowSeparatorLeading) { _ in AvatarLayout.listSize + 12 }
    }

    private func phoneSummary(_ call: RecentPhoneCall) -> String {
        let number = PhoneNumberPresentation(e164: call.callbackNumber)
        let type = number.metadata.numberType ?? localized("Phone")
        if let duration = call.call.completion?.durationText { return type + " · " + duration }
        if call.isMissed { return type }
        return number.outcomeSummary(call.outcome)
    }

    private func basstokSummary(_ value: RecentBasstokCall) -> String {
        let media = localized(value.call.media == .video ? "Basstok Video" : "Basstok Audio")
        return value.status == .ended ? media : value.outcome + " · " + media
    }

    private func title(_ call: RecentCall) -> String {
        switch call {
        case .phone(let value): phoneTitle(value)
        case .basstok(let value): value.title(excluding: state.currentMemberIdentity)
        }
    }

    private func phoneTitle(_ call: RecentPhoneCall) -> String {
        peerTitle(number: call.callbackNumber,
            fallback: PhoneNumberPresentation(e164: call.callbackNumber).displayNumber ?? localized("Number unavailable"))
    }

    private func peerTitle(number: String?, fallback: String) -> String {
        if number == state.verifiedPhoneNumber, number != nil, let name = state.ownDisplayName { return name }
        return peerContact(number)?.title ?? fallback
    }

    private func peerContact(_ number: String?) -> ContactDirectoryEntry? {
        guard state.privateContacts.canRead, let number else { return nil }
        return history.displayedContact(in: contactRead(number))
    }


    private func phoneAvatarTarget(_ call: RecentPhoneCall) -> ContactTarget? {
        peerAvatarTarget(call.callbackNumber)
    }

    private func peerAvatarTarget(_ number: String?) -> ContactTarget? {
        guard let number else { return nil }
        if number == state.verifiedPhoneNumber, let owner = state.currentMemberIdentity { return .member(owner) }
        if let contact = peerContact(number) {
            return contact.name.source.savedReference.map(ContactTarget.savedContact) ?? contact.target
        }
        return .phone(number)
    }

    private func clear() {
        suspendReads()
        earlierFailed = false; discardedNewerCalls = false
        nextCursor = nil; loading = true; loaded = false; failed = false; calls = []
        filter = .calls; query = ""
        if let presentedScope { history.clear(in: presentedScope) }
        presentedScope = nil; path = []
    }

    private func suspendReads() {
        historyLoadID = UUID(); activityLoad?.cancel()
        loading = false; loadingEarlier = false
        history.texts.cancel(); history.faxes.cancel()
    }

    // One current Recents batch (newest, retry or continuation). Even a
    // successor task waits for its cancelled predecessor's transport to
    // unwind before issuing another same-owner history request.
    private func replaceActivityLoad(earlier: Bool,
        operation: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never> {
        let predecessor = activityLoad
        suspendReads()
        let loadID = historyLoadID
        loading = !earlier; loadingEarlier = earlier
        let work = Task {
            defer {
                if loadID == historyLoadID {
                    activityLoad = nil; loading = false; loadingEarlier = false
                }
            }
            await predecessor?.value
            guard !Task.isCancelled, loadID == historyLoadID else { return }
            await operation(loadID)
        }
        activityLoad = work
        return work
    }

    private func readIsCurrent(_ loadID: UUID, scope: PersonalPresentation.Scope) -> Bool {
        !Task.isCancelled && loadID == historyLoadID && scope.matchesAccountRead(state.personalPresentationScope) &&
            state.isAuthenticated && !state.accountPresentationUnavailable && !state.accountAddressUnavailable &&
            !state.phoneVerificationRequired && state.selectedTab == .phone
    }

    private func load(explicitlyRequested: Bool = true, retryFailedOnly: Bool = false) async {
        guard !Task.isCancelled, let captured = privateScope, state.selectedTab == .phone else { return }
        let readCalls = !retryFailedOnly || (filter.includesCalls && failed)
        let readTexts = !retryFailedOnly || (selectedTexts && history.texts.failed && !history.texts.retryEarlier)
        let readFaxes = !retryFailedOnly || (selectedFaxes && history.faxes.failed && !history.faxes.retryEarlier)
        guard readCalls || readTexts || readFaxes else { return }
        let scope = state.personalPresentationScope
        let entry = entryRevision
        let operation = replaceActivityLoad(earlier: false) { loadID in
            guard readIsCurrent(loadID, scope: scope) else { return }
            history.bind(scope); presentedScope = scope
            let previousFailure = failed
            let previousEarlierFailure = earlierFailed
            if readCalls && explicitlyRequested { earlierFailed = false; failed = false }
            // All private phone history reads share the same Account authorization
            // fence on the Engine. Start the useful call page first, then read the
            // other bounded sources without contending with our own requests.
            if readCalls {
                do {
                    let result = try await readPhoneHistoryWithContentionRetry(stillCurrent: {
                        readIsCurrent(loadID, scope: scope)
                    }) { try await state.callHistory() }
                    guard readIsCurrent(loadID, scope: scope) else { return }
                    history.store(result, scope: state.personalPresentationScope)
                    calls = result.items; nextCursor = result.nextCursor
                    loaded = true; discardedNewerCalls = false; failed = false; earlierFailed = false
                    resolveKnownActivity(loadID)
                } catch {
                    guard readIsCurrent(loadID, scope: scope) else { return }
                    if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                        history.clearCallPage(in: scope)
                        calls = []; nextCursor = nil; loaded = false; discardedNewerCalls = false
                        failed = true; earlierFailed = false
                    } else if shouldPresentPhoneHistoryRefreshFailure(error, hasSavedData: loaded,
                        explicitlyRequested: explicitlyRequested) {
                        failed = true; earlierFailed = false
                    } else if !explicitlyRequested {
                        failed = previousFailure
                        earlierFailed = previousEarlierFailure && loaded && nextCursor != nil
                    } else {
                        failed = false; earlierFailed = false
                    }
                    if failed { historyFailed(entry) }
                }
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            await loadPrivateHistory(history.texts, captured: captured, loadID: loadID,
                explicitlyRequested: explicitlyRequested, enabled: readTexts) { api, owner, before, limit in
                try await api.externalSMSTexts(owner: owner, beforeSequence: before, limit: limit)
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            await loadPrivateHistory(history.faxes, captured: captured, loadID: loadID,
                explicitlyRequested: explicitlyRequested, enabled: readFaxes) { api, owner, before, limit in
                try await api.privatePhoneFaxes(owner: owner, beforeSequence: before, limit: limit)
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            history.pruneNames(keeping: calls, scope: scope)
            if let empty = history.entryEmpty(in: scope, privateScope: privateScope,
                includesTexts: state.showsPrivatePhoneActivity, includesFaxes: state.showsPrivatePhoneActivity) {
                historyLoaded(entry, empty, query.isEmpty && filter == .calls)
            } else { historyFailed(entry) }
        }
        await withTaskCancellationHandler { await operation.value } onCancel: { operation.cancel() }
    }

    private func resolveKnownActivity(_ loadID: UUID) {
        guard loadID == historyLoadID, !Task.isCancelled, state.selectedTab == .phone else { return }
        if history.entryEmpty(in: state.personalPresentationScope, privateScope: privateScope,
            includesTexts: state.showsPrivatePhoneActivity, includesFaxes: state.showsPrivatePhoneActivity) == false {
            // One known row or continuation already rules out an empty default.
            // The independent slower histories can finish in the visible list.
            historyLoaded(entryRevision, false, false)
        }
    }

    private func loadPrivateHistory<Record: PhoneHistoryRecord>(
        _ window: PhoneHistoryWindow<Record>, captured: PrivatePhoneScope, loadID: UUID,
        earlier: Bool = false, explicitlyRequested: Bool = true, enabled: Bool,
        read: @escaping @MainActor @Sendable (BasstokAPI, MemberIdentity, UInt64, Int) async throws -> PhoneHistoryPage<Record>
    ) async {
        guard enabled, state.showsPrivatePhoneActivity, captured.matchesRead(privateScope), loadID == historyLoadID else { return }
        await window.load(in: captured, earlier: earlier, explicitlyRequested: explicitlyRequested,
            stillCurrent: { loadID == historyLoadID && captured.matchesRead(privateScope) && state.selectedTab == .phone }) { before, limit in
            try await state.withPhoneAuthorization { api in
                try await read(api, captured.owner, before, limit)
            }
        }
        if loadID == historyLoadID, captured.matchesRead(privateScope), !Task.isCancelled {
            resolveKnownActivity(loadID)
            if window.failed { historyFailed(entryRevision) }
        }
    }

    private func loadEarlier() {
        guard selectedHasMore, !loading, !loadingEarlier, let captured = privateScope else { return }
        let scope = state.personalPresentationScope
        let retrying = selectedEarlierFailed
        let before = filter.includesCalls && (!retrying || earlierFailed) ? nextCursor : nil
        let readTexts = selectedTexts && history.texts.nextBefore != nil && (!retrying || history.texts.retryEarlier)
        let readFaxes = selectedFaxes && history.faxes.nextBefore != nil && (!retrying || history.faxes.retryEarlier)
        guard before != nil || readTexts || readFaxes else { return }
        _ = replaceActivityLoad(earlier: true) { loadID in
            guard readIsCurrent(loadID, scope: scope) else { return }
            if before != nil { earlierFailed = false }
            if let before {
                do {
                    let result = try await readPhoneHistoryWithContentionRetry(stillCurrent: {
                        readIsCurrent(loadID, scope: scope) && nextCursor == before
                    }) { try await state.callHistory(cursor: before) }
                    guard readIsCurrent(loadID, scope: scope), nextCursor == before else { return }
                    let identities = Set(calls.map(\.id))
                    guard result.items.allSatisfy({ !identities.contains($0.id) }) else {
                        throw BasstokTransportError.invalidResponse
                    }
                    if calls.count + result.items.count > 1000 { discardedNewerCalls = true }
                    calls = Array((calls + result.items).suffix(1000))
                    nextCursor = result.nextCursor
                } catch {
                    guard readIsCurrent(loadID, scope: scope) else { return }
                    if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                        history.clearCallPage(in: scope)
                        calls = []; nextCursor = nil; loaded = false; failed = true; discardedNewerCalls = false
                    } else { earlierFailed = true }
                }
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            await loadPrivateHistory(history.texts, captured: captured, loadID: loadID,
                earlier: true, enabled: readTexts) { api, owner, before, limit in
                try await api.externalSMSTexts(owner: owner, beforeSequence: before, limit: limit)
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            await loadPrivateHistory(history.faxes, captured: captured, loadID: loadID,
                earlier: true, enabled: readFaxes) { api, owner, before, limit in
                try await api.privatePhoneFaxes(owner: owner, beforeSequence: before, limit: limit)
            }
            guard readIsCurrent(loadID, scope: scope) else { return }
            history.pruneNames(keeping: calls, scope: scope)
        }
    }

    private func contactRead(_ number: String?) -> CallHistoryPresentation.ContactRead {
        .init(context: .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: number ?? "", contactsRevision: state.privateContacts.revision, kind: .call),
            revision: history.contactRefreshRevision, entry: navigationEntry,
            active: state.privateContacts.canRead && state.selectedTab == .phone && scenePhase == .active)
    }
    private func loadName(_ requested: CallHistoryPresentation.ContactRead) async {
        let number = requested.context.query
        guard requested.active, !number.isEmpty, number != state.verifiedPhoneNumber else { return }
        await history.readName(requested, stillCurrent: { requested == contactRead(number) }) { query, cursor, limit in
            try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients,
                limit: limit, exactPhone: true)
        }
    }
}

extension CallHistoryPresentation.ContactRead {
    fileprivate func forNumber(_ number: String?) -> Self {
        .init(context: .init(scope: context.scope, authorization: context.authorization, query: number ?? "",
                             contactsRevision: context.contactsRevision, kind: .call),
              revision: revision, entry: entry, active: active)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.entry == rhs.entry && lhs.active == rhs.active &&
            lhs.context.matchesExactCallPresentation(rhs.context)
    }
}

private struct RecentCallIdentity<Avatar: View>: View {
    let name: String
    let summary: String
    let direction: String
    let date: Date?
    let missed: Bool
    let id: String
    var detail: String? = nil
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        HStack(spacing: 12) {
            avatar()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name).font(.headline).foregroundStyle(missed ? Color.red : Color.primary)
                HStack(spacing: 4) {
                    Image(systemName: direction).accessibilityHidden(true)
                    Text(verbatim: summary).accessibilityIdentifier("recent-call-outcome-type-" + id)
                }.font(.subheadline).foregroundStyle(.secondary)
                if let detail {
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let date {
                Text(verbatim: timestamp(date)).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func timestamp(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return localized("Yesterday") }
        if let week = calendar.date(byAdding: .day, value: -7, to: .now), date > week {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits).year(.twoDigits))
    }
}

private struct RecentCallActionLabel: View {
    let title: String
    let symbol: String
    let inList: Bool

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(inList ? .body : .title3)
                .frame(width: inList ? 40 : 56, height: inList ? 40 : 56)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            if !inList { Text(verbatim: title).font(.caption) }
        }
        .foregroundStyle(.tint)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

private struct RecentBasstokCallDetail: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let value: RecentBasstokCall
    let sourceAccountID: String
    @ObservedObject var runtime: CallRuntime
    @State private var recordingSource: CallSession?
    @State private var showsRecordings = false
    @State private var readingRecordings = false
    @State private var failed = false

    var body: some View {
        List {
            ContactCardIdentity(name: value.title(excluding: state.currentMemberIdentity), identifier: "recent-basstok-call") {
                let participants = value.call.participants.filter { $0.member != state.currentMemberIdentity }
                if participants.count == 1, let person = participants.first {
                    SavedContactAvatar(name: person.displayName, target: .member(person.member), size: 240,
                        available: { authorizedSource })
                } else {
                    Image(systemName: "person.2.circle.fill").resizable().scaledToFit().foregroundStyle(.secondary)
                        .frame(width: 240, height: 240).accessibilityHidden(true)
                }
            } actions: {
                RecentBasstokCallAction(value: value, sourceAccountID: sourceAccountID, runtime: runtime)
            }
            Section {
                if let date = value.date {
                    LabeledContent(localized("Started")) { Text(date, format: .dateTime.month(.wide).day().year().hour().minute()) }
                }
                if let ended = value.call.completion?.endedAt, let date = RecentPhoneCall.date(ended) {
                    LabeledContent(localized("Ended")) { Text(date, format: .dateTime.month(.wide).day().year().hour().minute()) }
                } else { Text(value.outcome) }
            }
            Section(localized("Participants")) {
                ForEach(value.call.participants, id: \.member) { person in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: person.displayName)
                        if let join = value.call.joins.first(where: { $0.member == person.member }),
                           let date = RecentPhoneCall.date(join.joinedAt) {
                            Text(localized("Joined {0}", date.formatted(date: .abbreviated, time: .shortened)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                Button(localized("Call recordings"), systemImage: "waveform") { openRecordings() }
                    .disabled(readingRecordings || !authorizedSource)
                if failed { Text(localized("Couldn’t open recordings. Check your access and try again.")) }
            }
        }
        .navigationTitle(localized("Call details"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationDestination(isPresented: $showsRecordings) {
            if let recordingSource { CallRecordingsView(target: value.call.locator, source: recordingSource) }
        }
        .onChange(of: state.personalPresentationScope) {
            recordingSource = nil; showsRecordings = false; dismiss()
        }
    }

    private var authorizedSource: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && state.connection?.accountID == sourceAccountID &&
            value.call.participants.contains { $0.member == state.currentMemberIdentity }
    }

    private func openRecordings() {
        guard authorizedSource, !readingRecordings else { return }
        readingRecordings = true; failed = false
        let scope = state.personalPresentationScope
        Task {
            do {
                let source = try await state.capturedCallSession()
                guard scope == state.personalPresentationScope, authorizedSource else { return }
                recordingSource = source; showsRecordings = true; readingRecordings = false
            } catch {
                if scope == state.personalPresentationScope { readingRecordings = false; failed = true }
            }
        }
    }
}

private struct RecentBasstokCallAction: View {
    @Environment(AppState.self) private var state
    let value: RecentBasstokCall
    let sourceAccountID: String
    @ObservedObject var runtime: CallRuntime
    var inList = false

    private var authorized: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && state.connection?.accountID == sourceAccountID &&
            value.call.participants.contains { $0.member == state.currentMemberIdentity }
    }
    private var isCurrentCall: Bool { runtime.call?.locator == value.call.locator }
    private var title: String {
        localized(isCurrentCall ? "Return to call" : value.call.media == .video ? "Video Call" : "Audio Call")
    }

    var body: some View {
        Button {
            guard authorized else { return }
            if isCurrentCall { runtime.presented = true }
            else if let opening = state.callOpening(.start(
                invitation: .init(participants: value.call.participants.map(\.member)), media: value.call.media)) {
                Task { await state.presentCall(opening) }
            }
        } label: {
            RecentCallActionLabel(title: title, symbol: value.call.media == .video ? "video.fill" : "phone.fill", inList: inList)
        }
        .buttonStyle(.plain)
        .disabled(!authorized || (!isCurrentCall && runtime.occupied))
        .accessibilityLabel(inList ? title + " " + value.title(excluding: state.currentMemberIdentity) : title)
        .accessibilityIdentifier(inList ? "recent-call-dial-" + RecentCall.basstok(value).id : "recent-basstok-call-again")
    }
}

struct RecentPhoneCallDetail: View {
    @Environment(AppState.self) private var state
    private struct Read: Equatable { let scope: PrivatePhoneScope?; let revision: Int }
    @Environment(\.scenePhase) private var scenePhase
    @State private var saved: PhoneCallerBlockState?
    @State private var publishedScope: PrivatePhoneScope?
    @State private var operation: Task<Void, Never>?
    @State private var confirmsBlock = false
    @State private var failed = false
    @State private var revision = 0
    private var scope: PrivatePhoneScope? {
        guard scenePhase == .active, call.callbackNumber != nil, state.connection?.accountID == sourceAccountID else { return nil }
        return PrivatePhoneScope(state: state)
    }

    let call: RecentPhoneCall
    let name: String
    let sourceAccountID: String
    // The resolved row supplies photo provenance; the saved call still owns callback authority.
    var avatarTarget: ContactTarget? = nil
    var continuesRecentsIntent = false

    private var direction: String {
        call.call.direction == .incoming ? localized("Incoming call") : localized("Outgoing call")
    }

    var body: some View {
        let number = PhoneNumberPresentation(e164: call.callbackNumber)
        List {
            ContactCardIdentity(name: name, identifier: "recent-call-detail") {
                if let target = avatarTarget ?? call.callbackNumber.map(ContactTarget.phone) {
                    SavedContactAvatar(name: name, target: target, size: 240, fallback: .initials,
                        available: { scope != nil && state.privateContacts.canRead })
                }
            } actions: {
                VStack(spacing: 12) {
                    if let display = number.displayNumber {
                        if name != display {
                            Text(verbatim: display).font(.subheadline)
                                .foregroundStyle(.secondary).textSelection(.enabled)
                                .accessibilityIdentifier("recent-call-number")
                        }
                        RecentPhoneCallAction(call: call, name: name, sourceAccountID: sourceAccountID,
                            continuesRecentsIntent: continuesRecentsIntent)
                    }
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    if let date = call.date {
                        Text(date, format: .dateTime.weekday(.wide).month(.wide).day().year().hour().minute())
                            .font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier("recent-call-date-time")
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text(direction)
                        if let duration = call.call.completion?.durationText {
                            Spacer()
                            Text(verbatim: duration).foregroundStyle(.secondary)
                                .accessibilityIdentifier("recent-call-duration")
                        }
                    }
                    if call.outcome != direction {
                        Text(call.outcome).foregroundStyle(call.isMissed ? Color.red : Color.secondary)
                    }
                }
            }
            if number.displayNumber != nil, state.privateContacts.canRead, state.connection?.accountID == sourceAccountID {
                Section {
                    NavigationLink {
                        RecentCallSavedContactChoices(callID: call.id, sourceAccountID: sourceAccountID)
                    } label: {
                        Text("Open Contact")
                    }
                    .accessibilityIdentifier("recent-call-open-contact")
                }
            }
            if number.hasMetadata {
                Section {
                    ForEach(number.facts(includeCountry: true)) { fact in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: fact.text)
                                .accessibilityIdentifier("recent-call-" + fact.kind.rawValue)
                            if fact.kind == .plan, let country = number.country {
                                Text(verbatim: country.flag).grayscale(1).accessibilityHidden(true)
                            }
                            if fact.kind == .carrier, let icon = PhoneOriginalCarrierIcon.resolve(number) {
                                icon.templateImage.resizable().scaledToFit()
                                    .frame(width: 28, height: 16).accessibilityHidden(true)
                            }
                        }
                        .font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } footer: {
                    if number.hasAllocation {
                        Text(PhoneNumberMetadata.allocationExplanation)
                            .accessibilityIdentifier("recent-call-allocation-explanation")
                    }
                }
            }
            callerBlockSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(localized("Call details"))
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Read(scope: scope, revision: revision)) {
            guard let scope else { saved = nil; publishedScope = nil; return }
            do {
                let value = try await state.phoneCallerBlock(callID: call.id)
                try Task.checkCancellation()
                guard self.scope == scope else { return }
                saved = value; publishedScope = scope; failed = false
            } catch { if !Task.isCancelled, self.scope == scope { failed = true } }
        }
        .confirmationDialog(localized("Block Caller"), isPresented: $confirmsBlock, titleVisibility: .visible) {
            Button(localized("Block Caller"), role: .destructive) { change(true) }
            Button(localized("Cancel"), role: .cancel) {}
        } message: { Text(localized("You will not receive telephone calls from this number.")) }
        .alert(localized("Couldn’t update caller blocking"), isPresented: Binding(
            get: { failed && saved != nil }, set: { if !$0 { failed = false } })) {
            Button(localized("OK"), role: .cancel) {}
        }
        .onChange(of: scope) { _, value in
            if value != publishedScope { operation?.cancel(); saved = nil; publishedScope = nil; confirmsBlock = false }
        }
        .onDisappear { operation?.cancel() }
    }

    // Loading belongs to the details
    // screen, so an initially empty lazy Section cannot prevent its own read.
    private var callerBlockSection: some View {
        Section {
            if scope != nil, scope == publishedScope, let saved, saved.canChange {
                Button(localized(saved.blocked ? "Unblock Caller" : "Block Caller"), role: saved.blocked ? nil : .destructive) {
                    if saved.blocked { change(false) } else { confirmsBlock = true }
                }
                .disabled(operation != nil).accessibilityIdentifier("recent-call-block")
            } else if failed, scope != nil {
                Button(localized("Try again")) { revision += 1 }
            }
        }
    }

    private func change(_ blocked: Bool) {
        guard let scope, scope == publishedScope, saved?.canChange == true, operation == nil else { return }
        operation = Task {
            defer { operation = nil }
            do {
                let value = try await state.phoneCallerBlock(callID: call.id, blocked: blocked)
                try Task.checkCancellation()
                guard self.scope == scope else { return }
                saved = value; failed = false
            } catch { if !Task.isCancelled, self.scope == scope { failed = true } }
        }
    }

}


private struct RecentCallContactScope: Equatable {
    let callID: String
    let phone: PrivatePhoneScope

    @MainActor init?(state: AppState, callID: String, sourceAccountID: String) {
        guard state.privateContacts.canRead, let phone = PrivatePhoneScope(state: state),
              phone.owner.accountID == sourceAccountID else { return nil }
        self.callID = callID
        self.phone = phone
    }
}

private func recentCallSavedContactName(_ details: SavedContactDetails) -> String {
    let contact = CNMutableContact()
    contact.namePrefix = details.name?.prefix ?? ""
    contact.givenName = details.name?.given ?? ""
    contact.middleName = details.name?.middle ?? ""
    contact.familyName = details.name?.family ?? ""
    contact.nameSuffix = details.name?.suffix ?? ""
    if let name = CNContactFormatter.string(from: contact, style: .fullName), !name.isEmpty { return name }
    return [details.name?.nickname, details.organization?.name].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? localized("Contact")
}


private struct RecentCallSavedContactChoices: View {
    let callID: String
    let sourceAccountID: String
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var publishedScope: RecentCallContactScope?
    @State private var page: SavedPrivateContactPage?
    @State private var cursor: String?
    @State private var busy = false
    @State private var failed = false
    @State private var changed = false
    @State private var generation = UUID()
    @State private var operation: Task<Void, Never>?
    @State private var selected: SavedContactReference?
    private var scope: RecentCallContactScope? {
        guard scenePhase == .active else { return nil }
        return .init(state: state, callID: callID, sourceAccountID: sourceAccountID)
    }
    private var currentPage: SavedPrivateContactPage? { scope != nil && scope == publishedScope ? page : nil }

    var body: some View {
        List {
            if scope == nil {
                ContentUnavailableView("Contacts unavailable", systemImage: "person.crop.circle")
            } else if busy {
                ProgressView("Loading contacts…")
            } else if failed {
                Text(changed ? "Contacts changed. Refresh to continue." : "Couldn’t load contacts. Try again.")
                    .foregroundStyle(.secondary)
                Button(changed ? "Refresh contacts" : "Try again") { start(cursor: changed ? nil : cursor) }
                    .accessibilityIdentifier("recent-call-contacts-retry")
            } else if let page = currentPage, let scope {
                Section {
                    ForEach(page.items, id: \.id) { record in
                        Button {
                            guard self.scope == scope, let visible = currentPage,
                                  visible.revision == page.revision,
                                  visible.items.contains(where: { $0.id == record.id }) else { return }
                            selected = .init(owner: scope.phone.owner, contactID: record.id)
                        } label: {
                            let title = recentCallSavedContactName(record.details)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: title)
                                if let organization = record.details.organization?.name, !organization.isEmpty, organization != title {
                                    Text(verbatim: organization).font(.subheadline).foregroundStyle(Color.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("recent-call-contact-choice-" + record.id)
                    }
                    if let next = page.nextCursor {
                        Button(page.items.isEmpty ? "Continue search" : "Next contacts") { start(cursor: next) }
                            .accessibilityIdentifier("recent-call-contacts-next")
                    } else if page.items.isEmpty {
                        Text(cursor == nil ? "No saved contacts contain this call’s number." : "No more matching contacts.")
                            .foregroundStyle(.secondary).accessibilityIdentifier("recent-call-contacts-empty")
                    }
                    if cursor != nil { Button("Start over") { start(cursor: nil) } }
                } footer: {
                    Text("These are separate saved records containing this call’s number. Choose the record you want to open.")
                }
            }
        }
        .navigationTitle("Contacts").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selected) { reference in
            RecentCallSavedContactAnnotations(reference: reference, callID: callID, sourceAccountID: sourceAccountID)
        }
        .task(id: scope) {
            cancel()
            publishedScope = nil; page = nil; selected = nil
            await load(cursor: nil)
        }
        .onDisappear { cancel() }
    }

    private func cancel() { generation = UUID(); operation?.cancel(); operation = nil; busy = false }
    private func start(cursor: String?) {
        cancel()
        operation = Task { await load(cursor: cursor) }
    }
    private func load(cursor: String?) async {
        guard let scope else { return }
        let read = UUID()
        generation = read
        self.cursor = cursor
        publishedScope = nil; page = nil; busy = true; failed = false; changed = false
        defer { if generation == read { busy = false } }
        do {
            let value = try await state.privateContacts.savedPrivateContacts(callID: callID, cursor: cursor, limit: 20)
            try Task.checkCancellation()
            guard generation == read, self.scope == scope else { return }
            guard value.items.count <= 20, Set(value.items.map(\.id)).count == value.items.count,
                  value.nextCursor == nil || value.nextCursor != cursor else { throw BasstokTransportError.invalidResponse }
            publishedScope = scope; page = value
        } catch {
            guard !Task.isCancelled, generation == read, self.scope == scope else { return }
            publishedScope = nil; page = nil; failed = true
            changed = (error as? BasstokAPIError)?.status == 409
        }
    }
}

private struct RecentCallSavedContactAnnotations: View {
    let reference: SavedContactReference
    let callID: String
    let sourceAccountID: String
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var publishedScope: RecentCallContactScope?
    @State private var record: SavedPrivateContact?
    @State private var failed = false
    @State private var revision = 0
    private var scope: RecentCallContactScope? {
        guard scenePhase == .active, let scope = RecentCallContactScope(state: state, callID: callID, sourceAccountID: sourceAccountID),
              scope.phone.owner == reference.owner else { return nil }
        return scope
    }
    private struct Read: Equatable {
        let scope: RecentCallContactScope?
        let reference: SavedContactReference
        let revision: Int
    }
    var body: some View {
        Form {
            if scope == nil {
                ContentUnavailableView("Contact unavailable", systemImage: "person.crop.circle")
            } else if let record, publishedScope == scope, record.id == reference.contactID {
                Section {
                    Text(verbatim: recentCallSavedContactName(record.details)).font(.title2.weight(.semibold))
                        .accessibilityIdentifier("recent-call-selected-contact-name")
                }
                SavedContactReadOnlyFields(reference: reference, scope: state.personalPresentationScope, record: record,
                    available: { scope != nil && publishedScope == scope && self.record?.id == reference.contactID })
            } else if failed {
                Text("Couldn’t load contact details. Try again.").foregroundStyle(.secondary)
                Button("Try again") { revision &+= 1 }
            } else { ProgressView("Loading contact…") }
        }
        .navigationTitle("Contact").navigationBarTitleDisplayMode(.inline)
        .task(id: Read(scope: scope, reference: reference, revision: revision)) {
            publishedScope = nil; record = nil; failed = false
            guard let scope else { return }
            do {
                let value = try await state.privateContacts.savedPrivateContact(reference)
                try Task.checkCancellation()
                guard self.scope == scope else { return }
                guard value.contact.id == reference.contactID else { throw BasstokTransportError.invalidResponse }
                publishedScope = scope; record = value.contact
            } catch {
                if !Task.isCancelled, self.scope == scope { failed = true }
            }
        }
        .onDisappear { publishedScope = nil; record = nil }
    }
}

private struct RecentPhoneCallAction: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let call: RecentPhoneCall
    let name: String
    let sourceAccountID: String
    var inList = false
    var continuesRecentsIntent = false

    private struct Request {
        let id: UUID
        let scope: PrivatePhoneScope
        let tab: AppTab
        let phoneNavigation: Int?
        let callID: String
        let number: String
        let selection: PhoneCallSelection
    }
    @State private var request: Request?
    @State private var operation: Task<Void, Never>?
    @State private var alternateAlert: UIAlertController?
    @State private var reviewedCall: PhoneCallPreview?
    @State private var failed = false
    @State private var destinationNotIncluded = false
    @State private var callerIDUnavailable = false

    private var history: CallHistoryPresentation { state.personalPresentation.callHistory }
    private var selection: PhoneCallSelection {
        if let line = call.call.sharedLineID { return .sharedLine(line) }
        if let line = call.call.lineID { return .privateLine(line) }
        return .managed
    }
    private var scope: PrivatePhoneScope? { PrivatePhoneScope(state: state) }

    var body: some View {
        if let number = call.callbackNumber,
           BasstokDistribution.includesPaidOffer || selection != .managed {
            quoteReviewedButton(number)
            .alert(localized(callerIDUnavailable ? "The selected caller ID is unavailable for this destination." :
                destinationNotIncluded ? "This number isn’t included" : "Couldn’t start the call"), isPresented: $failed) {
                // An unavailable saved selection which was not reviewed as an
                // explicit personal caller ID may only clear that preference.
                if callerIDUnavailable && selection == .managed && state.hasPersonalCallerIDPreference {
                    Button(localized("Use Basstok number")) { chooseBasstokOnly(number) }
                }
                Button(localized("OK"), role: .cancel) {}
            }
            .onDisappear { retire() }
            .onChange(of: scope) { _, current in
                if let request, !request.scope.matchesRead(current) { retire() }
            }
            .onChange(of: state.phoneNavigationRevision) { if request?.phoneNavigation != nil { retire() } }
            .onChange(of: state.selectedTab) { if let request, request.tab != state.selectedTab { retire() } }
            .onChange(of: scenePhase) { _, phase in if phase == .background { retire() } }
            .onChange(of: history.pendingTelephoneDial) { _, identity in
                if let request, request.phoneNavigation != nil, request.id != identity { retire() }
            }
            .onChange(of: call.callbackNumber) { retire() }
            .onChange(of: selection) { retire() }
        }
    }

    private func quoteReviewedButton(_ number: String) -> some View {
        let title = localized(call.call.direction == .incoming ? "Call Back" : "Call")
        let review = Binding<Bool>(
            get: { reviewedCall != nil },
            set: { if !$0, reviewedCall != nil, let request { finish(request, includingReview: true) } }
        )
        return Button { start(number) } label: {
            RecentCallActionLabel(title: title, symbol: "phone.fill", inList: inList)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title + " " + name)
        .accessibilityIdentifier(inList ? "recent-call-dial-" + call.id : "recent-call-start")
        .disabled(request != nil || operation != nil || (continuesRecentsIntent && history.pendingTelephoneDial != nil))
        .alert(localized("Call") + " " + name, isPresented: review, presenting: reviewedCall) { quote in
            Button(localized("Call")) { confirmQuote(quote) }
            Button(localized("Cancel"), role: .cancel) {
                if let request { finish(request, includingReview: true) }
            }
        } message: { quote in
            Text(phoneCallQuoteTerms(quote).joined(separator: "\n"))
        }
    }

    private func begin(_ number: String) -> Request? {
        guard request == nil, operation == nil,
              let scope, scope.owner.accountID == sourceAccountID, number == call.callbackNumber else { return nil }
        let identity: UUID
        if continuesRecentsIntent {
            guard state.selectedTab == .phone,
                  let owned = history.beginTelephoneDial(in: state.personalPresentationScope) else { return nil }
            identity = owned
        } else { identity = UUID() }
        let target = Request(id: identity, scope: scope, tab: state.selectedTab,
            phoneNavigation: continuesRecentsIntent ? state.phoneNavigationRevision : nil,
            callID: call.id, number: number, selection: selection)
        request = target
        failed = false; destinationNotIncluded = false; callerIDUnavailable = false
        return target
    }

    private func current(_ target: Request) -> Bool {
        !Task.isCancelled && request?.id == target.id && target.scope.matchesRead(scope) && state.selectedTab == target.tab &&
            (target.phoneNavigation.map { $0 == state.phoneNavigationRevision && history.pendingTelephoneDial == target.id } ?? true) &&
            target.callID == call.id &&
            target.number == call.callbackNumber && target.selection == selection
    }

    private func finish(_ target: Request, includingReview: Bool = false) {
        guard request?.id == target.id else { return }
        operation = nil
        if includingReview { reviewedCall = nil }
        if alternateAlert == nil && reviewedCall == nil {
            request = nil
            if target.phoneNavigation != nil { history.finishTelephoneDial(target.id) }
        }
    }

    private func retire() {
        operation?.cancel(); operation = nil
        reviewedCall = nil
        if let alert = alternateAlert {
            alternateAlert = nil
            if alert.presentingViewController != nil { alert.dismiss(animated: false) }
        }
        if let target = request {
            request = nil
            if target.phoneNavigation != nil { history.finishTelephoneDial(target.id) }
        }
        failed = false; destinationNotIncluded = false; callerIDUnavailable = false
    }

    private func report(_ error: Error, for target: Request) {
        guard current(target), !(error is CancellationError) else { return }
        destinationNotIncluded = (error as? BasstokAPIError)?.isManagedCallDestinationNotIncluded == true
        callerIDUnavailable = (error as? BasstokAPIError)?.isCallerIDUnavailable == true
        failed = true
    }

    private func start(_ number: String) {
        guard let target = begin(number) else { return }
        operation = Task {
            defer { finish(target) }
            do {
                var preview: PhoneCallPreview?
                if target.selection == .managed {
                    if state.canReadCallerIDSelection { _ = try await state.refreshPhoneCallerIDSelection() }
                    guard current(target) else { return }
                    let intent = state.managedCallerIDIntent
                    do {
                        preview = try await state.previewPhoneCall(number: target.number, callerIDIntent: intent)
                    } catch {
                        if (error as? BasstokAPIError)?.isCallerIDUnavailable == true,
                           target.phoneNavigation != nil, case .selected(.verifiedPersonal, _) = intent {
                            if !presentAlternate(for: target, rejected: intent), current(target) { failed = true }
                            return
                        }
                        throw error
                    }
                }
                try await reviewAndDial(target, preview: preview)
            } catch { report(error, for: target) }
        }
    }

    private func reviewAndDial(_ target: Request, preview: PhoneCallPreview?) async throws {
        guard current(target) else { return }
        if let preview, preview.available, preview.needsQuoteReview {
            reviewedCall = preview
            return
        }
        try await dial(target, preview: preview)
    }

    private func confirmQuote(_ preview: PhoneCallPreview) {
        guard let target = request, current(target), reviewedCall == preview else { return }
        reviewedCall = nil
        operation = Task {
            defer { finish(target) }
            do { try await dial(target, preview: preview) }
            catch { report(error, for: target) }
        }
    }

    private func dial(_ target: Request, preview: PhoneCallPreview?) async throws {
        guard current(target) else { return }
        if let preview, !preview.available { failed = true; return }
        if !state.phoneMicrophoneAllowed { await state.enablePhonePush() }
        guard current(target), state.phoneMicrophoneAllowed else { return }
        let context = target.scope.publication.sessionAuthorizationContextID
        switch target.selection {
        case .managed:
            guard let preview else { throw BasstokTransportError.invalidResponse }
            failed = !state.dialPreviewedPhoneCall(preview, context: context)
        case let .sharedLine(lineID):
            let registration = try await state.sharedCalling()
            guard current(target), let line = registration.lines.first(where: { $0.id == lineID }) else { return }
            failed = !state.dialSharedPhoneCall(line: line, number: target.number, context: context)
        case let .privateLine(lineID):
            let lines = try await state.withPhoneAuthorization { try await $0.privatePhoneLines() }
            guard current(target), let line = lines.first(where: { $0.id == lineID }), let connection = line.calling else { return }
            failed = !state.dialPrivatePhoneCall(lineID: lineID, connectionID: connection.connectionID, number: target.number, context: context)
        }
    }


    // This particular rejection precedes admission. A native dialog on the
    // stable active-window presenter supplies explicit replacement consent.
    // UIKit's dismissal completion (not a timer or alert binding) owns the
    // handoff to the existing full-screen call presentation.
    private func presentAlternate(for target: Request, rejected: PhoneCallerIDIntent) -> Bool {
        guard current(target), target.phoneNavigation != nil, target.selection == .managed, scenePhase == .active,
              state.managedCallerIDIntent == rejected,
              let number = state.phoneCallerIDSelection?.capability?.basstokNumber else { return false }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).filter(\.isKeyWindow)
        guard windows.count == 1, let presenter = windows[0].rootViewController,
              presenter.viewIfLoaded?.window === windows[0], presenter.presentedViewController == nil else { return false }
        let alternate = PhoneCallerIDIntent.selected(.basstok, number: number)
        let alert = UIAlertController(title: localized("The selected caller ID is unavailable for this destination."),
            message: localized("This also changes your caller ID setting."), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: localized("Cancel"), style: .cancel) { [weak alert] _ in
            if let alert { completeAlternate(alert, target: target, rejected: rejected, alternate: alternate, accepted: false) }
        })
        alert.addAction(UIAlertAction(title: localized("Call with Basstok number"), style: .default) { [weak alert] _ in
            if let alert { completeAlternate(alert, target: target, rejected: rejected, alternate: alternate, accepted: true) }
        })
        alternateAlert = alert
        presenter.present(alert, animated: true)
        guard alert.presentingViewController != nil || presenter.presentedViewController === alert else {
            alternateAlert = nil
            return false
        }
        return true
    }

    private func completeAlternate(_ alert: UIAlertController, target: Request, rejected: PhoneCallerIDIntent,
                                   alternate: PhoneCallerIDIntent, accepted: Bool) {
        guard alternateAlert === alert, current(target) else { retire(); return }
        let resume = {
            guard alternateAlert === alert else { return }
            // Native completion must describe retirement of this exact alert,
            // not another presentation or its still-visible animation.
            let dismissed = alert.presentingViewController?.presentedViewController !== alert
            alternateAlert = nil
            guard dismissed, current(target), accepted, state.managedCallerIDIntent == rejected,
                  case let .selected(.basstok, number) = alternate,
                  state.phoneCallerIDSelection?.capability?.basstokNumber == number else { finish(target); return }
            operation = Task {
                defer { finish(target) }
                do {
                    guard current(target), state.managedCallerIDIntent == rejected else { return }
                    let chosen = try await state.choosePhoneCallerID(.basstok)
                    guard current(target), chosen.intent == alternate, state.managedCallerIDIntent == alternate else { return }
                    let preview = try await state.previewPhoneCall(number: target.number, callerIDIntent: alternate)
                    try await reviewAndDial(target, preview: preview)
                } catch { report(error, for: target) }
            }
        }
        if alert.isBeingDismissed, let transition = alert.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in resume() }) { return }
        if let presenter = alert.presentingViewController { presenter.dismiss(animated: true, completion: resume) }
        else { resume() }
    }

    private func chooseBasstokOnly(_ number: String) {
        guard selection == .managed, state.hasPersonalCallerIDPreference, let target = begin(number) else { return }
        operation = Task {
            defer { finish(target) }
            do { _ = try await state.choosePhoneCallerID(.basstok) }
            catch { report(error, for: target) }
        }
    }
}
