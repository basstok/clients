import SwiftUI
import UIKit


struct NewMessageRecipientEntry: Equatable {
    struct Hosted: Equatable {
        let contact: PersonalContactTarget
        let member: MemberIdentity
        let displayName: String
    }

    enum Token: Equatable {
        case member(Participant)
        case hosted(Hosted)

        var displayName: String {
            switch self {
            case .member(let person): person.displayName
            case .hosted(let person): person.displayName
            }
        }

        var isHosted: Bool {
            if case .hosted = self { true } else { false }
        }

        func matches(_ other: Self) -> Bool {
            switch (self, other) {
            case let (.member(first), .member(second)): first.id == second.id
            case let (.hosted(first), .hosted(second)): first.member == second.member
            default: false
            }
        }
    }

    private(set) var tokens: [Token] = []
    var input = BoundedMemberSearchInput("")

    var members: [Participant] { tokens.compactMap { if case .member(let person) = $0 { person } else { nil } } }
    var hosted: [Hosted] { tokens.compactMap { if case .hosted(let person) = $0 { person } else { nil } } }
    var participantIDs: [String] { members.map(\.id) }
    var hasExternalInput: Bool {
        newMessageEmailAddress(input.text) != nil || pickedPhoneNumber(input.text) != nil
    }
    var canContinue: Bool { !tokens.isEmpty && input.text.isEmpty }

    mutating func select(_ member: Participant) { select(.member(member)) }
    mutating func selectHosted(_ person: Hosted) { select(.hosted(person)) }

    private mutating func select(_ token: Token) {
        guard tokens.first.map({ $0.isHosted == token.isHosted }) ?? true else { return }
        if !tokens.contains(where: { $0.matches(token) }) {
            guard canSelectNewMessageParticipant(selectedCount: tokens.count) else { return }
            tokens.append(token)
        }
        input = BoundedMemberSearchInput("")
    }

    mutating func updateTokens(_ candidates: [Participant]) {
        updateRecipientTokens(candidates.map(Token.member))
    }

    mutating func updateRecipientTokens(_ candidates: [Token]) {
        var selected: [Token] = []
        for candidate in candidates {
            guard canSelectNewMessageParticipant(selectedCount: selected.count) else { break }
            if !selected.contains(where: { $0.matches(candidate) }) { selected.append(candidate) }
        }
        guard let first = selected.first else { tokens = []; return }
        guard selected.allSatisfy({ $0.isHosted == first.isHosted }) else { return }
        tokens = selected
    }

    mutating func reset() { self = Self() }
}


struct RecipientField: UIViewRepresentable {
    @Binding var entry: NewMessageRecipientEntry
    @Binding var isEditing: Bool
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.delegate = context.coordinator
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.leftView = nil
        field.leftViewMode = .never
        field.clearButtonMode = .never
        field.allowsDeletingTokens = true
        field.allowsCopyingTokens = false
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.keyboardType = .default
        field.returnKeyType = .done
        field.accessibilityIdentifier = "new-message-recipient"
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.afterDeletion = { [weak coordinator = context.coordinator] field in coordinator?.changed(field) }
        let toolbar = UIToolbar()
        toolbar.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: localized("Done"), style: .done,
                target: context.coordinator, action: #selector(Coordinator.finishEditing))]
        toolbar.sizeToFit()
        field.inputAccessoryView = toolbar
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        field.isEnabled = context.environment.isEnabled
        let changedTokens = field.tokens.compactMap(Coordinator.recipientToken) != entry.tokens
        if changedTokens {
            field.tokens = entry.tokens.map { recipient in
                let token = UISearchToken(icon: nil, text: recipient.displayName)
                token.representedObject = recipient
                return token
            }
        }
        if field.markedTextRange == nil, field.text != entry.input.text { field.text = entry.input.text }
        if changedTokens {
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
        }
        field.accessibilityLabel = accessibilityLabel
        field.placeholder = accessibilityLabel
        coordinator.updateAccessibility(field)
        field.wantsFocus = isEditing && field.isEnabled
        if field.wantsFocus, field.window != nil, !field.isFirstResponder { field.becomeFirstResponder() }
        else if !field.wantsFocus, field.isFirstResponder { field.resignFirstResponder() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Field, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        return CGSize(width: width.isFinite ? max(1, width) : 240,
            height: max(44, (uiView.font?.lineHeight ?? 22) + 14))
    }

    static func dismantleUIView(_ field: Field, coordinator: Coordinator) {
        coordinator.updating = true
        field.delegate = nil
        field.afterDeletion = nil
        field.resignFirstResponder()
    }

    final class Field: UISearchTextField {
        var wantsFocus = false
        var afterDeletion: ((Field) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, wantsFocus { becomeFirstResponder() }
        }

        override func deleteBackward() {
            super.deleteBackward()
            afterDeletion?(self)
        }
    }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: RecipientField
        var updating = false

        init(_ parent: RecipientField) { self.parent = parent }

        @objc func finishEditing() {
            if !updating { parent.isEditing = false }
        }

        @objc func changed(_ field: UISearchTextField) {
            guard !updating else { return }
            var entry = parent.entry
            entry.updateRecipientTokens(field.tokens.compactMap(Self.recipientToken))
            if field.markedTextRange == nil {
                entry.input = BoundedMemberSearchInput(field.text(in: field.textualRange) ?? "")
            }
            if entry != parent.entry { parent.entry = entry }
            updateAccessibility(field)
        }

        func updateAccessibility(_ field: UISearchTextField) {
            var values = parent.entry.tokens.map(\.displayName)
            if !parent.entry.input.text.isEmpty { values.append(parent.entry.input.text) }
            field.accessibilityValue = values.joined(separator: ", ")
        }

        static func recipientToken(_ token: UISearchToken) -> NewMessageRecipientEntry.Token? {
            if let value = token.representedObject as? NewMessageRecipientEntry.Token { return value }
            return (token.representedObject as? Participant).map(NewMessageRecipientEntry.Token.member)
        }

        func textFieldDidChangeSelection(_ textField: UITextField) {
            if let field = textField as? UISearchTextField { changed(field) }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !updating, !parent.isEditing { parent.isEditing = true }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if !updating, parent.isEditing { parent.isEditing = false }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            guard !updating else { return false }
            parent.isEditing = false
            textField.resignFirstResponder()
            return false
        }
    }
}

// One explicit replacement of the comma-delimited address being edited. Other
// unsent recipients survive; a late result cannot act on a different caret/input.
struct EmailRecipientCompletion: Equatable {
    let input: String
    let selection: NSRange
    var range: Range<String.Index>? {
        guard selection.length == 0, let caret = Range(selection, in: input)?.lowerBound else { return nil }
        let start = input[..<caret].lastIndex(of: ",").map { input.index(after: $0) } ?? input.startIndex
        let end = input[caret...].firstIndex(of: ",") ?? input.endIndex
        return start..<end
    }
    var query: String { range.map { String(input[$0]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "" }
    func replacing(with address: String) -> String? {
        guard let range, let address = newMessageEmailAddress(address) else { return nil }
        let replacement = (range.lowerBound == input.startIndex ? "" : " ") + address
        let result = input.replacingCharacters(in: range, with: replacement)
        guard result.utf8.count <= 5118, personalEmailRecipients(result) != nil else { return nil }
        return result
    }
}

struct EmailRecipientField: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var enabled
    @Binding var recipient: String
    @Binding var isEditing: Bool
    var label = "To"
    var identifier = "email-compose-to"
    @State private var contactSaving = PrivateContactPickerPresentation()
    @State private var selectionFailed = false
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var visible = false
    @State private var search = RecipientSearch()
    private var completion: EmailRecipientCompletion { .init(input: recipient, selection: selection) }
    private var context: RecipientSearch.Context {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
              query: completion.query, contactsRevision: state.privateContacts.revision,
              emailRevision: state.personalPresentation.mailbox.emailRevision, mailboxRevision: state.personalPresentation.mailbox.mailboxAccessRevision, kind: .email)
    }
    private var searching: Bool {
        visible && enabled && isEditing && scenePhase == .active && state.privateContacts.canRead && !context.query.isEmpty
    }
    private struct ReadIdentity: Equatable {
        let context: RecipientSearch.Context
        let completion: EmailRecipientCompletion
        let active: Bool
    }
    private var readIdentity: ReadIdentity { .init(context: context, completion: completion, active: searching) }
    var body: some View {
        let rendered = readIdentity
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                EmailRecipientEditor(recipient: $recipient, isEditing: $isEditing, selectionChanged: { range in
                    guard rendered.context.scope == state.personalPresentationScope,
                          rendered.context.authorization == state.sessionAuthorizationContextID else { return }
                    selection = range
                }, label: label, identifier: identifier)
                    .padding(.top, firstLineInset)
                RecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
                    enabled: true, iconOnly: true, kind: .email, iconName: "plus.circle", identifier: identifier == "email-compose-to" ? "email-contact-picker" : identifier + "-contact-picker",
                    prepare: { isEditing = false }) { input in
                        guard let input else { return }
                        guard let address = newMessageEmailAddress(input) else { selectionFailed = true; return }
                        let proposed = recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? address : recipient + ", " + address
                        guard proposed.utf8.count <= 5118, personalEmailRecipients(proposed) != nil else { selectionFailed = true; return }
                        recipient = proposed; selectionFailed = false
                    }
                    .frame(width: 44, height: 44)
            }
            PrivateContactPickerStatus(model: contactSaving)
            if selectionFailed { Text("Couldn’t use that address. Enter the email address instead.").font(.footnote).foregroundStyle(.secondary) }
            // Mail completion is optional background work. Only actual choices
            // join the To/Cc/Bcc layout; lookup state must not move the editor.
            if searching, search.context == context, !search.entries.isEmpty {
                RecipientSearchResults(search: search, identifier: "email-recipient", selected: { entry in
                    guard rendered == readIdentity, search.context == rendered.context, search.entries.contains(entry),
                          case let .email(address) = entry.target,
                          let value = rendered.completion.replacing(with: address) else { return }
                    recipient = value; selectionFailed = false; isEditing = false
                }, load: { more in await load(more: more) })
            }
        }
        .alignmentGuide(.firstTextBaseline) { dimensions in
            dimensions[.top] + firstLineInset + UIFont.preferredFont(forTextStyle: .body).ascender
        }
        .task(id: readIdentity) {
            search.clear()
            guard searching else { return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            await load()
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; search.clear() }
        .onChange(of: state.sessionAuthorizationContextID) { selectionFailed = false; search.clear() }
    }

    private func load(more: Bool = false) async {
        let requested = readIdentity
        guard requested.active else { return }
        await search.load(requested.context, more: more, stillCurrent: { requested == readIdentity }) { query, cursor, limit in
            try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit)
        }
    }

    private var firstLineInset: CGFloat { max(0, (44 - UIFont.preferredFont(forTextStyle: .body).lineHeight) / 2) }
}

struct EmailRecipientEditor: UIViewRepresentable {
    @Binding var recipient: String
    @Binding var isEditing: Bool
    var selectionChanged: ((NSRange) -> Void)? = nil
    var label = "To"
    var identifier = "email-compose-to"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let field = UITextView()
        let coordinator = context.coordinator
        coordinator.field = field
        field.delegate = coordinator
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.backgroundColor = .clear
        field.textColor = .label
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.isScrollEnabled = false
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.keyboardType = .emailAddress
        field.returnKeyType = .done
        field.accessibilityIdentifier = identifier
        field.accessibilityLabel = localized("{0}: Email addresses", localized(label))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let toolbar = UIToolbar()
        toolbar.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: localized("Done"), style: .done, target: coordinator,
                action: #selector(Coordinator.finishEditing))]
        toolbar.sizeToFit()
        field.inputAccessoryView = toolbar
        return field
    }

    func updateUIView(_ field: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        if field.markedTextRange == nil, field.text != recipient {
            field.text = recipient
        }
        field.isEditable = context.environment.isEnabled
        field.isUserInteractionEnabled = context.environment.isEnabled
        field.accessibilityValue = recipient
        field.accessibilityIdentifier = identifier
        field.accessibilityLabel = localized("{0}: Email addresses", localized(label))
        if !field.isEditable, field.isFirstResponder { field.resignFirstResponder() }
        else if isEditing, field.window != nil, !field.isFirstResponder { field.becomeFirstResponder() }
        else if !isEditing, field.isFirstResponder { field.resignFirstResponder() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let proposedWidth = proposal.width ?? 240
        let width = proposedWidth.isFinite ? max(1, proposedWidth) : 240
        let lineHeight = uiView.font?.lineHeight ?? 22
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        uiView.isScrollEnabled = fitted.height > lineHeight * 5
        return CGSize(width: width, height: min(lineHeight * 5, max(lineHeight, fitted.height)))
    }

    static func dismantleUIView(_ field: UITextView, coordinator: Coordinator) {
        coordinator.updating = true
        field.delegate = nil
        field.resignFirstResponder()
        coordinator.field = nil
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: EmailRecipientEditor
        weak var field: UITextView?
        var updating = false

        init(_ parent: EmailRecipientEditor) { self.parent = parent }

        func publish(_ field: UITextView, commit: Bool) {
            guard !updating, field.markedTextRange == nil else { return }
            var value = field.text ?? ""
            let candidate = value.hasSuffix(",") ? String(value.dropLast()) : value
            if commit, let parsed = personalEmailRecipients(candidate) {
                value = parsed.joined(separator: ", ")
                updating = true
                field.text = value
                updating = false
            }
            if parent.recipient != value { parent.recipient = value }
            parent.selectionChanged?(field.selectedRange)
            field.accessibilityValue = value
        }

        func textViewDidChange(_ field: UITextView) { publish(field, commit: false) }

        func textViewDidChangeSelection(_ field: UITextView) {
            if !updating, field.markedTextRange == nil { parent.selectionChanged?(field.selectedRange) }
        }

        @objc func finishEditing() {
            guard !updating, let field else { return }
            publish(field, commit: true)
            parent.isEditing = false
            field.resignFirstResponder()
        }

        func textViewDidBeginEditing(_ field: UITextView) {
            if !updating { parent.isEditing = true }
        }

        func textViewDidEndEditing(_ field: UITextView) {
            publish(field, commit: true)
            if !updating { parent.isEditing = false }
        }

        func textView(_ field: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n" { finishEditing(); return false }
            return Self.permitsReplacement(in: field, range: range, replacement: text)
        }

        static func permitsReplacement(in field: UITextView, range: NSRange, replacement: String) -> Bool {
            if replacement.isEmpty { return true }
            let text = field.text ?? ""
            guard let selectedRange = Range(range, in: text) else { return false }
            let remainingBytes = text.utf8.count - text[selectedRange].utf8.count
            return remainingBytes <= 5118 && replacement.utf8.count <= 5118 - remainingBytes
        }
    }
}


@MainActor @Observable
final class RecipientSearch {
    enum Kind: Equatable { case text, call, fax, email, message }
    struct Context: Equatable {
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let query: String
        var contactsRevision: UInt64 = 0
        var emailRevision: UInt64 = 0
        var mailboxRevision: UInt64 = 0
        var kind: Kind = .text

        // Account metadata can refresh independently of its exact current
        // Member, credentials, privacy and contact generation.
        func matchesExactCallPresentation(_ other: Self) -> Bool {
            kind == .call && other.kind == .call && query == other.query &&
                scope.matchesAccountRead(other.scope) && authorization == other.authorization &&
                contactsRevision == other.contactsRevision && emailRevision == other.emailRevision &&
                mailboxRevision == other.mailboxRevision
        }
    }
    private(set) var context: Context?
    private(set) var entries: [ContactDirectoryEntry] = []
    private(set) var nextCursor: String?
    private(set) var busy = false
    private(set) var failed = false
    private var hasUniqueCallMatch = false
    private var nameHistoryDiscarded = false
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private var callPresentationContext: Context?
    private var callPresentationEntries: [ContactDirectoryEntry] = []
    private var callLookupPending = false
    private var exactCallPresentation: (context: Context, entry: ContactDirectoryEntry)?

    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil
        context = nil; entries = []; nextCursor = nil; busy = false; failed = false
        hasUniqueCallMatch = false
        nameHistoryDiscarded = false
        callPresentationContext = nil; callPresentationEntries = []; callLookupPending = false
        exactCallPresentation = nil
    }

    // A bounded read presentation may outlive its query while the same owner
    // edits. It is never the source of a selection or calling permission.
    func displayedCallEntries(in requested: Context) -> [ContactDirectoryEntry] {
        guard requested.kind == .call else { return [] }
        if context == requested, !entries.isEmpty { return entries }
        guard let previous = callPresentationContext, previous.kind == .call,
              previous.scope == requested.scope, previous.authorization == requested.authorization,
              previous.contactsRevision == requested.contactsRevision,
              previous.emailRevision == requested.emailRevision,
              previous.mailboxRevision == requested.mailboxRevision else { return [] }
        return callPresentationEntries
    }

    func hasCurrentCallEntries(in requested: Context) -> Bool {
        requested.kind == .call && context == requested && !busy && !failed && !callLookupPending
    }

    // Only a completed exact response supplies this read-only row label and
    // photo provenance. Neither partial refresh pages nor cancellation replace
    // it, and it can never make a previous recipient choice selectable.
    func displayedExactCallRecipient(in requested: Context) -> ContactDirectoryEntry? {
        guard let saved = exactCallPresentation, saved.context.matchesExactCallPresentation(requested) else { return nil }
        return saved.entry
    }

    // Call info may share the keypad's current recipient read.
    func waitForLookup() async { await operation?.value }

    // Keep a known exact label across
    // refresh; the keypad may also keep its previous bounded display separately.
    // Neither grants call authority or makes previous choices selectable.
    func pauseCallLookup(_ requested: Context, retainingPresentation: Bool = false) {
        let presentation = retainingPresentation ? displayedCallEntries(in: requested) : []
        let exactPresentation = displayedExactCallRecipient(in: requested)
        let retained = exactCallEntries(for: requested)
        let unique = context == requested && hasUniqueCallMatch
        let discarded = context == requested && nameHistoryDiscarded
        clear()
        guard requested.kind == .call else { return }
        context = requested; entries = retained
        if let exactPresentation { exactCallPresentation = (requested, exactPresentation) }
        hasUniqueCallMatch = unique
        nameHistoryDiscarded = discarded
        if retainingPresentation {
            callPresentationContext = requested; callPresentationEntries = presentation
            callLookupPending = true
        }
    }

    func selectCallRecipient(_ entry: ContactDirectoryEntry, in requested: Context) -> String? {
        guard requested.kind == .call, context == requested, entries.contains(entry),
              case let .phone(number) = entry.target else { return nil }
        let discarded = nameHistoryDiscarded
        clear()
        context = .init(scope: requested.scope, authorization: requested.authorization, query: number,
            contactsRevision: requested.contactsRevision, emailRevision: requested.emailRevision,
            mailboxRevision: requested.mailboxRevision, kind: .call)
        entries = [entry]
        hasUniqueCallMatch = true
        nameHistoryDiscarded = discarded
        return number
    }

    // A complete, unique exact result can label the dial itself. Partial and
    // ambiguous queries remain choices; a label never grants call authority.
    func exactCallRecipient(in requested: Context) -> ContactDirectoryEntry? {
        guard requested.kind == .call, context == requested, hasUniqueCallMatch, nextCursor == nil,
              PhoneCall.validNumber(requested.query), entries.count == 1,
              entries[0].target == .phone(requested.query) else { return nil }
        return entries[0]
    }

    private func exactCallEntries(for requested: Context) -> [ContactDirectoryEntry] {
        guard requested.kind == .call, context == requested else { return [] }
        return entries.filter { $0.target == .phone(requested.query) }
    }

    private func withoutDiscardedNameProvenance(_ values: [ContactDirectoryEntry]) -> [ContactDirectoryEntry] {
        guard nameHistoryDiscarded else { return values }
        return values.map { entry in
            guard entry.name.source.savedReference != nil else { return entry }
            return .init(target: entry.target, name: .init(text: entry.displayName, source: .ambiguous),
                reasons: entry.reasons, actions: entry.actions, chat: entry.chat, latest: entry.latest)
        }
    }

    func load(_ requested: Context, more: Bool = false, allowsEmptyPhoneQuery: Bool = false,
              stillCurrent: @escaping @MainActor () -> Bool,
              read: @escaping @MainActor (String, String?, Int) async throws -> ContactDirectoryPage) async {
        guard !Task.isCancelled, (!requested.query.isEmpty || (allowsEmptyPhoneQuery &&
              [.call, .text, .fax].contains(requested.kind))), requested.query.utf8.count <= 256,
              stillCurrent() else { return }
        if requested != context {
            let retainedPresentation = displayedExactCallRecipient(in: requested)
            clear(); context = requested
            if let retainedPresentation { exactCallPresentation = (requested, retainedPresentation) }
        }
        guard !busy, !more || nextCursor != nil else { return }
        let cursor = more ? nextCursor : nil
        let retained = exactCallEntries(for: requested)
        let attempt = UUID()
        generation = attempt; busy = true; failed = false
        if requested.kind == .call { callLookupPending = true }
        let task = Task {
            defer { if generation == attempt { busy = false; operation = nil } }
            do {
                var position = cursor
                var window: [ContactDirectoryEntry] = more ? entries : []
                var cursors = Set<String>()
                if let cursor { cursors.insert(cursor) }
                let exactPhoneQuery = requested.kind == .call && PhoneCall.validNumber(requested.query)
                for _ in 0..<(exactPhoneQuery ? 16 : 8) {
                    try Task.checkCancellation()
                    let limit = window.count == 50 ? 50 : 50 - window.count
                    let page = try await read(requested.query, position, limit)
                    guard !Task.isCancelled, generation == attempt, stillCurrent() else { return }
                    guard page.items.count <= limit else {
                        throw BasstokTransportError.invalidResponse
                    }
                    if let next = page.nextCursor, !cursors.insert(next).inserted {
                        throw BasstokTransportError.invalidResponse
                    }
                    for entry in page.items where Self.accepts(entry, kind: requested.kind) {
                        if let existing = window.firstIndex(where: { $0.target == entry.target }) {
                            window[existing] = try window[existing].merging(entry)
                        } else { window.append(entry) }
                    }
                    if window.count > 50 {
                        window.removeFirst(window.count - 50)
                        // Lost contributions may have conflicted with a later
                        // reappearing record. One query bit replaces no history.
                        nameHistoryDiscarded = true
                    }
                    window = withoutDiscardedNameProvenance(window)
                    entries = window
                    position = page.nextCursor
                    nextCursor = position
                    hasUniqueCallMatch = requested.kind == .call && cursor == nil && position == nil &&
                        window.count == 1 && window[0].target == .phone(requested.query)
                    if requested.kind == .call, !window.isEmpty || position == nil {
                        callPresentationContext = requested; callPresentationEntries = window
                    }
                    if position == nil || window.count == 50 { break }
                }
                if requested.kind == .call, nextCursor == nil {
                    exactCallPresentation = exactCallRecipient(in: requested).map { (requested, $0) }
                }
                callLookupPending = false
            } catch {
                guard !Task.isCancelled, generation == attempt, stillCurrent() else { return }
                let exact = exactCallEntries(for: requested)
                entries = isTemporaryPhoneReadFailure(error) ? withoutDiscardedNameProvenance(exact.isEmpty ? retained : exact) : []
                hasUniqueCallMatch = hasUniqueCallMatch && entries.count == 1
                nextCursor = nil; failed = true
                if !isTemporaryPhoneReadFailure(error) {
                    callPresentationContext = nil; callPresentationEntries = []
                    exactCallPresentation = nil
                }
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func accepts(_ entry: ContactDirectoryEntry, kind: Kind) -> Bool {
        switch entry.target {
        case let .email(address):
            return (kind == .email || kind == .message) && entry.actions.contains(.email) && newMessageEmailAddress(address) != nil
        case let .phone(number):
            guard newMessagePhoneNumber(number) != nil else { return false }
            switch kind {
            case .call: return entry.actions.contains(.call)
            case .text: return entry.actions.contains(.sms)
            case .fax: return entry.actions.contains(.fax)
            case .email: return false
            case .message: return entry.actions.contains(.call) || entry.actions.contains(.sms) || entry.actions.contains(.fax)
            }
        default: return false
        }
    }
}

struct RecipientSearchResults: View {
    let search: RecipientSearch
    let identifier: String
    let selected: (ContactDirectoryEntry) -> Void
    let load: (Bool) async -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(search.entries) { entry in
                Button { selected(entry) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.title).foregroundStyle(.primary)
                        if let value = entry.secondaryValue { Text(verbatim: value).font(.subheadline).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless).accessibilityIdentifier(identifier + "-" + entry.target.key)
            }
            // Optional recipient completion adds choices, never a pending row.
            if search.failed && search.context?.kind != .call {
                Text(localized("Contacts unavailable")).font(.footnote).foregroundStyle(.secondary)
                Button(localized("Try again")) { Task { await load(false) } }
            }
            if search.nextCursor != nil {
                Button(localized("More contacts")) { Task { await load(true) } }.disabled(search.busy)
            }
        }
    }
}

struct PhoneRecipientEntry<Focus: Hashable>: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var recipient: String
    let focus: FocusState<Focus?>.Binding
    let recipientFocus: Focus
    let enabled: Bool
    @State private var search = RecipientSearch()
    @State private var visible = false
    @State private var pickerAuthorization = UUID()
    @State private var contactSaving = PrivateContactPickerPresentation()
    private var focused: Bool {
        get { focus.wrappedValue == recipientFocus }
        nonmutating set {
            if newValue { focus.wrappedValue = recipientFocus }
            else if focus.wrappedValue == recipientFocus { focus.wrappedValue = nil }
        }
    }

    private var context: RecipientSearch.Context {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: recipient.trimmingCharacters(in: .whitespacesAndNewlines), contactsRevision: state.privateContacts.revision)
    }
    private var searching: Bool {
        visible && enabled && focused && scenePhase == .active && state.privateContacts.canRead && !context.query.isEmpty
    }
    private var readIdentity: ReadIdentity { .init(context: context, active: searching) }
    private struct ReadIdentity: Equatable {
        let context: RecipientSearch.Context
        let active: Bool
    }

    var body: some View {
        let ownerScope = state.personalPresentationScope
        let authorization = state.sessionAuthorizationContextID
        let renderedContext = context
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize { Text(localized("To") + ":").foregroundStyle(.secondary) }
            HStack(alignment: .center, spacing: 8) {
                if !dynamicTypeSize.isAccessibilitySize { Text(localized("To") + ":").foregroundStyle(.secondary)
                    .accessibilityIdentifier("personal-text-recipient-label")
                }
                TextField(localized("Name or phone number"), text: Binding(get: { recipient }, set: { value in
                    guard enabled, value.utf8.count <= 256, ownerScope == state.personalPresentationScope,
                          authorization == state.sessionAuthorizationContextID else { return }
                    recipient = value
                }))
                .keyboardType(.default).textContentType(.telephoneNumber)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused(focus, equals: recipientFocus).submitLabel(.done).onSubmit { focused = false }
                .disabled(!enabled).accessibilityIdentifier("personal-text-recipient")
                PhoneRecipientContactPicker(authorization: pickerAuthorization, saving: contactSaving, enabled: enabled && state.privateContacts.canRead,
                    action: .text,
                    iconOnly: true, iconName: "plus.circle", identifier: "personal-text-contacts",
                    prepare: { focused = false }) { input in
                        guard visible, enabled, scenePhase == .active, state.privateContacts.canRead,
                              authorization == state.sessionAuthorizationContextID, ownerScope == state.personalPresentationScope,
                              let input, let number = pickedPhoneNumber(input) else { return }
                        recipient = number
                        focused = false
                    }
                    .frame(width: 44, height: 44)
            }
            .font(.body)
            .task(id: readIdentity) {
                search.clear()
                guard searching else { return }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                await load()
            }
            .onChange(of: state.personalPresentationScope) {
                pickerAuthorization = UUID(); focused = false; search.clear()
            }
            .onAppear { visible = true }
            .onDisappear { visible = false; pickerAuthorization = UUID(); search.clear() }
            PrivateContactPickerStatus(model: contactSaving)
            if enabled, pickedPhoneNumber(recipient) != nil, newMessagePhoneNumber(recipient) == nil {
                Text(localized("Enter a number with its country code."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if searching, search.context == context {
                ForEach(search.entries) { entry in
                    Button {
                        guard searching, search.context == renderedContext, renderedContext == context,
                              search.entries.contains(entry), case let .phone(number) = entry.target else { return }
                        recipient = number
                        focused = false
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: entry.title).foregroundStyle(.primary)
                            if let value = entry.secondaryValue {
                                Text(verbatim: value).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("personal-text-contact-" + entry.target.key)
                }
                // Keep automatic lookup quiet while the person edits To.
                if search.failed {
                    Text(localized("Contacts unavailable")).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("personal-text-contacts-unavailable")
                    Button(localized("Try again")) { Task { await load() } }
                }
                if search.nextCursor != nil {
                    Button(localized("More contacts")) { Task { await load(more: true) } }
                        .disabled(search.busy).accessibilityIdentifier("personal-text-contacts-more")
                }
            }
        }
    }

    private func load(more: Bool = false) async {
        let requested = readIdentity
        guard requested.active else { return }
        await search.load(requested.context, more: more, stillCurrent: { requested == readIdentity }) { query, cursor, limit in
            try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit)
        }
    }
}
