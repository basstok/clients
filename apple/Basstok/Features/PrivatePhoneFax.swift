import CoreTransferable
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct PrivatePhoneFaxComposer: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var number: String
    @State private var faxMode = true
    @State private var draft = PrivatePhoneFaxDraft()
    @State private var picker: PhoneFaxDocumentPicker?
    private let embedded: Bool
    private let closeWorkspace: (() -> Void)?
    private let document: FaxDocumentSeed?
    private let initialLineID: String?
    @State private var consumedDocument = false
    init(number: String = "", embedded: Bool = false, closeWorkspace: (() -> Void)? = nil,
         document: FaxDocumentSeed? = nil, lineID: String? = nil) {
        _number = State(initialValue: number)
        self.embedded = embedded
        self.closeWorkspace = closeWorkspace
        self.document = document; initialLineID = lineID
    }
    var body: some View {
        Group {
            if embedded { content } else { NavigationStack { content } }
        }
        .task {
            guard let document, !consumedDocument, document.scope == state.personalPresentationScope else { return }
            consumedDocument = true
            draft.bind(scope: document.scope); draft.lineID = initialLineID
            let generation = draft.generation
            draft.documentSubject = document.subject
            draft.preparing = true
            let operation = Task {
                defer { if generation == draft.generation { draft.preparing = false; draft.operation = nil } }
                do {
                    let pages = try await FaxDocument.prepare(data: document.data)
                    guard generation == draft.generation, document.scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    draft.pages = pages; draft.documentSubject = document.subject
                } catch {
                    if generation == draft.generation, !Task.isCancelled { draft.status = "Couldn’t prepare this PDF. Choose another document." }
                }
            }
            draft.operation = operation
            await withTaskCancellationHandler(operation: { await operation.value }, onCancel: { operation.cancel() })
        }
    }
    private var content: some View {
        PrivatePhoneFaxComposerContent(number: $number, faxMode: $faxMode, draft: draft, picker: $picker,
            embedded: embedded, close: close, finish: close)
    }

    private func close() {
        if let closeWorkspace { closeWorkspace() } else { dismiss() }
    }
}

private struct PrivatePhoneFaxComposerContent: View {
    @Binding var number: String
    @Binding var faxMode: Bool
    let draft: PrivatePhoneFaxDraft
    @Binding var picker: PhoneFaxDocumentPicker?
    var embedded = false
    let close: () -> Void
    let finish: () -> Void

    var body: some View {
        PrivatePhoneFaxView(number: $number, faxMode: $faxMode, draft: draft, documentPicker: $picker)
            .navigationTitle(draft.attempted ? "Fax" : "Send Fax").navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(embedded)
            .toolbar {
                ToolbarItem(placement: draft.attempted ? .confirmationAction : .cancellationAction) {
                    Button(draft.attempted ? "Done" : "Cancel") {
                        if draft.attempted { draft.clear(); faxMode = false }
                        else { close() }
                    }
                        .disabled(draft.sending)
                        .accessibilityIdentifier("fax-close")
                }
            }
            .onChange(of: faxMode) { _, enabled in if !enabled { finish() } }
    }
}


struct PrivatePhoneFaxView: View {
    private struct Selection: Equatable {
        let scope: PersonalPresentation.Scope
        let lineID: String?
    }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Binding var number: String
    @Binding var faxMode: Bool
    let draft: PrivatePhoneFaxDraft
    @Binding var documentPicker: PhoneFaxDocumentPicker?
    private struct Info: Hashable {
        let id = UUID()
        let scope: PrivatePhoneScope
        let sender: PrivatePhoneFaxSender?
        let recipient: String
        let usesPersonalAllowance: Bool
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }
    @FocusState private var recipientFocused: Bool
    @State private var contactSaving = PrivateContactPickerPresentation()
    @State private var sending = PrivatePhoneFaxSendingOptions()
    @State private var checkingResult = false
    @State private var picking = false
    @State private var scanning = false
    @State private var info: Info?
    @State private var pickerGeneration: UUID?
    @State private var pickerScope: PersonalPresentation.Scope?
    private var phoneScope: PrivatePhoneScope? {
        state.showsPrivatePhoneActivity ? state.phoneActivityPrivateScope : nil
    }
    private var availability: PrivatePhoneFaxSending? { sending.value(in: phoneScope, lineID: draft.lineID) }
    private var current: Bool {
        draft.scope == state.personalPresentationScope && state.isAuthenticated && !state.accountPresentationUnavailable
    }
    private var pickerCurrent: Bool {
        current && pickerGeneration == draft.generation && pickerScope == draft.scope && !draft.attempted && !voiceActive
    }
    private var voiceActive: Bool {
        guard let phone = state.foregroundPhone else { return false }
        return phone.call != nil || phone.outgoingNumber != nil || phone.cleanupFailed
    }
    private var recipient: String {
        draft.submission?.input.recipient ?? PhoneDialNumber(number,
            defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)).e164 ?? ""
    }

    private var senderIdentity: PrivatePhoneFaxSender? {
        draft.attempted ? draft.senderIdentity : sending.sender(in: phoneScope, lineID: draft.lineID)
    }

    private struct ResultRead: Equatable {
        let scope: PersonalPresentation.Scope
        let generation: UUID
        let attemptID: String?
        let active: Bool
    }

    private var canEdit: Bool { current && !draft.attempted && !voiceActive }
    private var canSend: Bool { canEdit && !draft.preparing && !draft.sending && !draft.pages.isEmpty && !recipient.isEmpty && availability?.available == true }

    private var recipientRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("To:").foregroundStyle(.secondary)
            if draft.attempted {
                Text(verbatim: PhoneCall.displayNumber(recipient))
                    .textSelection(.enabled).accessibilityIdentifier("fax-attempt-recipient")
                Spacer(minLength: 0)
            } else {
                TextField("Fax number", text: $number)
                    .keyboardType(.phonePad).textContentType(.telephoneNumber)
                    .focused($recipientFocused).disabled(!canEdit)
                    .accessibilityIdentifier("fax-recipient")
                PhoneRecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
                    enabled: canEdit, action: .fax, iconOnly: true, identifier: "fax-contact-picker",
                    prepare: { recipientFocused = false }, selected: { selected in
                        guard canEdit, let selected else { return }
                        guard let value = pickedPhoneNumber(selected) else {
                            draft.status = "Couldn’t use that contact. Enter the phone number instead."
                            return
                        }
                        number = value; draft.status = nil
                    })
            }
        }
        .frame(minHeight: 44)
    }

    private var senderRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("From:").foregroundStyle(.secondary).accessibilityIdentifier("fax-sender-label")
            if !draft.attempted, !sending.lines.isEmpty || draft.lineID != nil {
                Picker("From", selection: Binding(get: { draft.lineID }, set: { draft.lineID = $0 })) {
                    Text("Basstok").tag(String?.none)
                    ForEach(sending.lines) { line in Text(line.calling?.address ?? "Phone line").tag(Optional(line.id)) }
                    if let lineID = draft.lineID, !sending.lines.contains(where: { $0.id == lineID }) {
                        Text("Selected fax line unavailable").tag(Optional(lineID))
                    }
                }
                .labelsHidden().pickerStyle(.menu).disabled(!canEdit)
                .accessibilityIdentifier("fax-sender-picker")
            }
            if let sender = senderIdentity {
                Text(verbatim: sender.addresses.count == 1 ? PrivatePhoneFaxSender.display(sender.addresses[0]) : localized("Shared Basstok number"))
                    .accessibilityIdentifier("fax-sender-identity")
                Spacer(minLength: 0)
                Button {
                    guard current, let scope = phoneScope else { return }
                    recipientFocused = false
                    info = .init(scope: scope, sender: sender, recipient: recipient, usesPersonalAllowance: draft.lineID == nil)
                } label: { SwiftUI.Label("Fax info", systemImage: "info.circle").labelStyle(.iconOnly) }
                    .accessibilityIdentifier("fax-info")
            } else {
                Text(sending.busy ? "Loading…" : "Unavailable").foregroundStyle(.secondary)
                    .accessibilityIdentifier("fax-sender-identity")
                Spacer(minLength: 0)
            }
        }
        .frame(minHeight: 44)
    }

    private func beginSend() {
        guard canSend, let availability,
              let submission = draft.begin(input: FaxSendInput(connectionID: availability.connectionID,
                recipient: recipient, pages: draft.transmissionPages, assignedNumber: availability.assignedNumber),
                senderNumbers: availability.senderNumbers,
                senderAddress: availability.senderAddress) else { return }
        recipientFocused = false
        send(submission)
    }

    private func faxInfo(_ info: Info) -> some View {
        Group {
            if info.scope == phoneScope, current {
                List {
                    if !info.recipient.isEmpty {
                        Section { LabeledContent("To", value: PhoneCall.displayNumber(info.recipient)) }
                    }
                    if let sender = info.sender {
                        Section {
                            ForEach(sender.addresses, id: \.self) { address in
                                LabeledContent(sender.title, value: PrivatePhoneFaxSender.display(address))
                            }
                        } footer: {
                            Text(sender.explanation).accessibilityIdentifier("fax-sender-explanation")
                        }
                    }
                    Section {
                        PhoneDocumentContext(usesPersonalAllowance: info.usesPersonalAllowance) {}
                    }
                }
            } else { ContentUnavailableView("Account unavailable", systemImage: "person.crop.circle.badge.exclamationmark") }
        }
        .navigationTitle("Fax info").navigationBarTitleDisplayMode(.inline)
    }

    var body: some View {
        let generation = draft.generation
        ScrollView {
            if current {
            VStack(alignment: .leading, spacing: 0) {
                recipientRow
                Divider()
                senderRow
                Divider()
                FaxDocumentAttachment(pages: Binding(get: { draft.pages }, set: { draft.pages = $0 }),
                    cover: Binding(get: { draft.cover }, set: { draft.cover = $0 }),
                    preparing: Binding(get: { draft.preparing }, set: { draft.preparing = $0 }),
                    status: Binding(get: { draft.status }, set: { draft.status = $0 }),
                    name: draft.documentSubject, readOnly: draft.attempted,
                    isCurrent: { current && draft.generation == generation && !voiceActive },
                    prefilledCover: .init(to: recipient, from: coverSender, subject: draft.documentSubject),
                    choose: { documentPicker = $0 }, remove: removeDocument)
                    .id(generation).disabled(!current || voiceActive).padding(.vertical, 20)
                PrivateContactPickerStatus(model: contactSaving)
                if draft.sending {
                    ProgressView("Sending fax…").accessibilityIdentifier("fax-sending")
                } else if let status = draft.status {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("fax-status")
                }
                if !draft.attempted, !sending.busy, availability?.available != true {
                    Button("Try again") { Task { await refresh() } }
                        .padding(.top, 8).accessibilityIdentifier("fax-refresh-sending")
                }
            }
            .padding(.horizontal)
            .frame(maxWidth: .infinity, alignment: .leading)
            } else { ProgressView().accessibilityLabel("Loading") }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemBackground))
        .accessibilityIdentifier("fax-composer-viewport")
        .toolbar {
            if !draft.attempted {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", systemImage: "arrow.up", action: beginSend)
                        .labelStyle(.iconOnly).disabled(!canSend).accessibilityIdentifier("fax-send")
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { recipientFocused = false }
            }
        }
        .navigationDestination(item: $info) { faxInfo($0) }
        .task(id: Selection(scope: state.personalPresentationScope, lineID: draft.lineID)) {
            draft.bind(scope: state.personalPresentationScope)
            await refresh()
            consumePicker()
        }
        .task(id: ResultRead(scope: state.personalPresentationScope, generation: generation,
            attemptID: draft.submission?.id, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            // The admitted POST belongs to the existing draft. Leaving a
            // preview or refreshing this screen must never dispatch it again.
            await draft.operation?.value
            guard !Task.isCancelled, let submission = draft.submission else { return }
            await refreshResult(submission)
        }
        .refreshable {
            if let submission = draft.submission { await refreshResult(submission) }
            else { await refresh() }
        }
        .onChange(of: documentPicker) { consumePicker() }
        .onChange(of: state.personalPresentationScope) {
            picking = false; scanning = false; info = nil; sending.clear(); checkingResult = false
        }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { retirePrivatePresentation() }
        }
        .onChange(of: state.isAuthenticated) { _, authenticated in
            if !authenticated { retirePrivatePresentation() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !draft.attempted { Task { await refresh() } }
        }
        .onDisappear { recipientFocused = false }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            guard pickerCurrent else { return }
            switch result {
            case .success(let urls): if !urls.isEmpty { prepare(urls) }
            case .failure: draft.status = "Couldn’t open this document. Choose another PDF."
            }
        }
        .sheet(isPresented: $scanning) {
            DocumentScanView(isCurrent: { scanning && pickerCurrent && !draft.preparing }) { result in
                scanning = false
                guard pickerCurrent else {
                    if case .success(let document) = result { document?.discard() }
                    return
                }
                switch result {
                case .success(let document):
                    if let document { prepare([document.url], scan: document) }
                case .failure: draft.status = "Couldn’t scan this document. Try again."
                }
            }
        }
    }

    private func removeDocument() {
        guard current, !draft.attempted else { return }
        let lineID = draft.lineID
        draft.clear(); draft.bind(scope: state.personalPresentationScope); draft.lineID = lineID
        documentPicker = nil
    }

    private func retirePrivatePresentation() {
        picking = false; scanning = false; info = nil; sending.clear(); checkingResult = false
        draft.clear(); number = ""; documentPicker = nil; faxMode = false
    }

    private func refresh() async {
        guard let scope = phoneScope, current, !draft.sending else { return }
        let lineID = draft.lineID
        await sending.load(in: scope, lineID: lineID, stillCurrent: { scope == phoneScope && lineID == draft.lineID },
            readLines: { try await state.withPhoneAuthorization { try await $0.privatePhoneLines() } },
            readSending: { try await state.withPhoneAuthorization { try await $0.privatePhoneFaxSending(lineID: lineID) } })
        guard !Task.isCancelled, scope == phoneScope, lineID == draft.lineID, !draft.attempted else { return }
        if let availability {
            draft.status = availability.available ? nil : localized("Fax is unavailable")
        } else {
            draft.status = "Couldn’t check fax availability. Try again."
        }
    }

    private func consumePicker() {
        guard let picker = documentPicker, current, !draft.attempted, !draft.preparing, !voiceActive else { return }
        documentPicker = nil; pickerGeneration = draft.generation; pickerScope = draft.scope
        recipientFocused = false
        switch picker { case .pdf: picking = true; case .scan: scanning = true }
    }

    private var coverSender: String {
        let name = state.member?.displayName ?? ""
        let address = senderIdentity?.addresses.count == 1 ? senderIdentity?.addresses.first : nil
        return [name, address].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func prepare(_ urls: [URL], scan: ScannedDocument? = nil) {
        guard pickerCurrent else { scan?.discard(); return }
        let previousName = draft.documentSubject
        if draft.pages.isEmpty { draft.documentSubject = urls.count == 1 ? urls[0].lastPathComponent : "Fax.pdf" }
        draft.preparing = true; draft.status = nil
        let generation = draft.generation
        let scope = draft.scope
        draft.operation = Task {
            defer { scan?.discard() }
            do {
                let pages = try await FaxDocument.appending(urls, to: draft.pages, cover: draft.cover)
                guard generation == draft.generation, scope == state.personalPresentationScope, !Task.isCancelled else { return }
                draft.documentSubject = draft.pages.isEmpty && urls.count == 1 ? urls[0].lastPathComponent : "Fax.pdf"
                draft.pages = pages; draft.preparing = false; draft.operation = nil
            } catch {
                guard generation == draft.generation, scope == state.personalPresentationScope else { return }
                draft.documentSubject = previousName
                draft.preparing = false; draft.status = "Couldn’t add these pages. Keep the complete fax within 20 pages and 16 MB. Your previous pages are still here."; draft.operation = nil
            }
        }
    }

    private func send(_ submission: PrivatePhoneFaxSubmission) {
        guard current, !voiceActive, let ownerScope = phoneScope else { return }
        let generation = draft.generation
        let scope = draft.scope
        draft.sending = true
        draft.operation = Task {
            guard generation == draft.generation, ownerScope == phoneScope, scope == state.personalPresentationScope else { return }
            do {
                let result = try await state.withPhoneAuthorization { try await $0.sendPrivatePhoneFax(submission, owner: ownerScope.owner) }
                guard generation == draft.generation, scope == state.personalPresentationScope,
                      result.owner == .personal(memberID: state.member?.id ?? "") else { return }
                draft.outcome = result.fax
                draft.status = result.fax.status == .delivered ? "Fax delivered." :
                    result.fax.status == .failed ? "Fax was not delivered." : "Fax delivery is unconfirmed."
            } catch {
                guard generation == draft.generation, scope == state.personalPresentationScope else { return }
                draft.status = "Fax delivery is unconfirmed."
            }
            guard generation == draft.generation, scope == state.personalPresentationScope else { return }
            draft.sending = false; draft.operation = nil
        }
    }

    private func refreshResult(_ submission: PrivatePhoneFaxSubmission) async {
        guard current, !draft.sending, !checkingResult, let ownerScope = phoneScope else { return }
        if let outcome = draft.outcome, outcome.status == .delivered || outcome.status == .failed { return }
        let generation = draft.generation
        checkingResult = true
        defer { if generation == draft.generation { checkingResult = false } }
        // A short foreground burst only reads the original request. A missing
        // receipt is uncertain, never permission to POST again. A saved receipt
        // is immutable, so stop once it is available, including unconfirmed.
        for delay in [0, 2, 4, 8, 15] {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, current, generation == draft.generation, ownerScope == phoneScope,
                  draft.submission?.id == submission.id else { return }
            do {
                let result = try await state.withPhoneAuthorization {
                    try await $0.privatePhoneFaxRequest(submission, owner: ownerScope.owner)
                }
                guard !Task.isCancelled, current, generation == draft.generation, ownerScope == phoneScope else { return }
                if let result {
                    draft.outcome = result.fax
                    draft.status = result.fax.status == .delivered ? "Fax delivered." :
                        result.fax.status == .failed ? "Fax was not delivered." : "Fax delivery is unconfirmed."
                    return
                }
            } catch {
                guard !Task.isCancelled, current, generation == draft.generation, ownerScope == phoneScope else { return }
            }
            draft.status = "Fax delivery is unconfirmed."
        }
    }

}


extension PrivatePhoneFax {
    var returnNumber: String? {
        guard fax.direction == .incoming else { return nil }
        return Self.endpointNumber(fax.from)
    }

    static func endpointNumber(_ value: String) -> String? {
        if PhoneCall.validNumber(value) { return value }
        let prefix = value.hasPrefix("sips:") ? "sips:" : "sip:"
        guard value.hasPrefix(prefix), SIPMessageInput.validRecipient(value) else { return nil }
        let parts = value.dropFirst(prefix.count).split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, PhoneCall.validNumber(String(parts[0])) else { return nil }
        return String(parts[0])
    }

    static func endpointText(_ value: String) -> String {
        endpointNumber(value).map { PhoneCall.displayNumber($0) } ?? localized("Number unavailable")
    }

    var directionText: String { localized(fax.direction == .incoming ? "Received fax" : "Outgoing fax") }
    var pageCountText: String { fax.pages == 1 ? localized("1 page") : localized("{0} pages", String(fax.pages)) }
    var statusText: String {
        switch fax.status {
        case .received: localized("Received")
        case .unconfirmed: localized("Delivery unconfirmed")
        case .delivered: localized("Delivered")
        case .failed: localized("Delivery failed")
        }
    }
}

// The Phone row opens the independently authorized receipt, not another
// history list. Document/markup/share still use the existing exact PDF view.
struct PrivatePhoneFaxReceiptView: View {
    @Environment(AppState.self) private var state
    let recordID: String
    @State private var history = PhoneHistoryWindow<PrivatePhoneFax>()
    @State private var revision = 0
    private var scope: PrivatePhoneScope? {
        guard !state.phoneVerificationRequired, !state.accountAddressUnavailable else { return nil }
        return PrivatePhoneScope(state: state)
    }
    var body: some View {
        Group {
            if let scope, let fax = history.items(in: scope).first(where: { $0.id == recordID }) {
                PrivatePhoneFaxDocument(fax: fax, scope: state.personalPresentationScope)
            } else if scope == nil {
                ContentUnavailableView(localized("Fax is unavailable"), systemImage: "doc")
            } else if history.failed {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Couldn’t open this fax"), systemImage: "doc")
                } actions: {
                    Button(localized("Try again")) { revision &+= 1 }
                }
            } else { ProgressView().accessibilityLabel(localized("Loading")) }
        }
        .navigationTitle(localized("Fax")).navigationBarTitleDisplayMode(.inline)
        .task(id: Read(scope: scope, revision: revision)) {
            guard let captured = scope else { history.clear(); return }
            let target = recordID
            await history.load(in: captured, stillCurrent: { captured.matchesRead(scope) }) { _, _ in
                try await state.withPhoneAuthorization { api in
                    PhoneHistoryPage(items: [try await api.privatePhoneFax(id: target, owner: captured.owner)])
                }
            }
        }
        .onDisappear { history.cancel() }
    }
    private struct Read: Equatable {
        let scope: PrivatePhoneScope?
        let revision: Int
    }
}

struct PrivatePhoneFaxReceiptSheet: View {
    private struct ReceiptDestination: Hashable { let id: String }
    private struct ReadIdentity: Equatable {
        let scope: PrivatePhoneScope?
        let recordID: String
    }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var history = PhoneHistoryWindow<PrivatePhoneFax>()
    @State private var initialSelection: ReceiptDestination?
    @State private var openedInitialRecord = false
    @State private var showsComposer = false
    @State private var draft = PrivatePhoneFaxDraft()
    @State private var number = ""
    @State private var faxMode = true
    @State private var picker: PhoneFaxDocumentPicker?
    let recordID: String
    private var scope: PrivatePhoneScope? { PrivatePhoneScope(state: state) }
    private var record: PrivatePhoneFax? { history.items(in: scope).first { $0.id == recordID } }
    private var current: Bool {
        scope != nil && history.scope == scope
    }
    private var composeTitle: String {
        draft.attempted ? "Review fax result" : draft.pages.isEmpty && !draft.preparing ? "Send Fax" : "Review fax document"
    }
    private func compose() { faxMode = true; showsComposer = true }
    var body: some View {
        NavigationStack {
            historyContent.navigationDestination(isPresented: $showsComposer) {
                PrivatePhoneFaxComposerContent(number: $number, faxMode: $faxMode, draft: draft, picker: $picker,
                    embedded: true, close: { dismiss() }, finish: { showsComposer = false })
            }
        }
        .onChange(of: showsComposer) { _, showing in if !showing { Task { await load() } } }
        .task(id: ReadIdentity(scope: scope, recordID: recordID)) { await load() }
        .onChange(of: state.personalPresentationScope) { clearComposer(); history.clear(); initialSelection = nil; dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { clearComposer(); history.clear(); initialSelection = nil; dismiss() }
        }
        .onDisappear { history.cancel() }
    }

    private var historyContent: some View {
        List {
                if history.failed {
                    Button("Couldn’t load faxes. Try again.") { Task { await load() } }
                        .accessibilityIdentifier("fax-history-retry")
                }
                if current, let fax = record {
                    NavigationLink {
                        if current { PrivatePhoneFaxDocument(fax: fax, scope: state.personalPresentationScope) }
                        else { ContentUnavailableView("Fax is unavailable", systemImage: "doc") }
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(PrivatePhoneFax.endpointText(fax.fax.direction == .incoming ? fax.fax.from : fax.fax.to))
                                        .font(.headline)
                                    Spacer(minLength: 8)
                                    if let date = fax.createdAt.basstokDate {
                                        Text(date.basstokRelativeText).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Text(fax.directionText).font(.subheadline).foregroundStyle(.secondary)
                                Text(fax.pageCountText + " · " + fax.statusText).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("private-fax-" + fax.id)
                }
            }
            .overlay {
                if history.busy && record == nil { ProgressView().accessibilityIdentifier("fax-history-loading") }
                else if current && history.loaded && record == nil && !history.failed {
                    ContentUnavailableView("Fax is unavailable", systemImage: "fax")
                }
            }
            .navigationTitle("Fax").navigationBarTitleDisplayMode(.large)
            .navigationDestination(item: $initialSelection) { destination in
                if current, let fax = record, fax.id == destination.id { PrivatePhoneFaxDocument(fax: fax, scope: state.personalPresentationScope) }
                else { ContentUnavailableView("Fax is unavailable", systemImage: "doc") }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("fax-inbox-close")
                }
                if scope != nil && record != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button(localized(composeTitle), systemImage: "square.and.pencil", action: compose)
                            .accessibilityIdentifier("fax-inbox-compose")
                    }
                }
            }
            .refreshable { await load() }
    }

    private func clearComposer() {
        draft.clear(); number = ""; picker = nil; faxMode = true; showsComposer = false
    }

    private func load() async {
        guard !Task.isCancelled, let admitted = scope else { return }
        let target = recordID
        await history.load(in: admitted,
            stillCurrent: { admitted == scope && target == recordID }) { _, _ in
            try await state.withPhoneAuthorization { api in
                PhoneHistoryPage(items: [try await api.privatePhoneFax(id: target, owner: admitted.owner)])
            }
        }
        guard !Task.isCancelled, admitted == scope, target == recordID,
              record != nil, !openedInitialRecord else { return }
        openedInitialRecord = true
        initialSelection = ReceiptDestination(id: target)
    }
}

private struct PrivatePhoneFaxDocument: View {
    private enum Presentation: Identifiable {
        case markup(ScannedDocument)
        case returning(FaxDocumentSeed)
        case sharing(ScannedDocument, ScannedDocument)
        var id: String {
            switch self {
            case .markup(let file): "markup:" + file.url.path
            case .returning(let seed): "return:" + seed.id.uuidString
            case .sharing(_, let report): "share:" + report.url.path
            }
        }
    }
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let revision: Int
    }
    @Environment(AppState.self) private var state
    let fax: PrivatePhoneFax
    let scope: PersonalPresentation.Scope
    @State private var data: Data?
    @State private var failed = false
    @State private var revision = 0
    @State private var presentation: Presentation?
    @State private var editedCopy: ScannedDocument?
    @State private var actionFailed = false
    private var current: Bool {
        scope == state.personalPresentationScope && state.isAuthenticated && !state.accountPresentationUnavailable &&
            fax.owner == .personal(memberID: state.member?.id ?? "")
    }
    var body: some View {
        Group {
            if current {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(fax.directionText).foregroundStyle(.primary)
                        LabeledContent("From", value: PrivatePhoneFax.endpointText(fax.fax.from))
                            .accessibilityElement(children: .combine).accessibilityLabel("From")
                            .accessibilityValue(PrivatePhoneFax.endpointText(fax.fax.from))
                            .accessibilityIdentifier("fax-receipt-from")
                        LabeledContent("To", value: PrivatePhoneFax.endpointText(fax.fax.to))
                            .accessibilityElement(children: .combine).accessibilityLabel("To")
                            .accessibilityValue(PrivatePhoneFax.endpointText(fax.fax.to))
                            .accessibilityIdentifier("fax-receipt-to")
                        HStack {
                            Text(fax.pageCountText)
                            Spacer()
                            Text(fax.statusText).accessibilityIdentifier("fax-receipt-status")
                        }
                        if let date = fax.createdAt.basstokDate {
                            Text(date, format: .dateTime.month().day().year().hour().minute())
                        }
                    }
                    .font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    .padding().background(Color(uiColor: .secondarySystemBackground))
                    if actionFailed { Text("Couldn’t open this document. Try again.").font(.callout).foregroundStyle(.secondary) }
                    Group {
                        if let data {
                            PhoneFaxPDFView(data: data).accessibilityIdentifier("fax-receipt-document")
                        } else if failed {
                            ContentUnavailableView {
                                SwiftUI.Label("Couldn’t open this fax", systemImage: "doc")
                            } actions: {
                                Button("Try again") { revision &+= 1 }.accessibilityIdentifier("fax-document-retry")
                            }
                        } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    }
                }
            } else { ContentUnavailableView("Fax is unavailable", systemImage: "doc") }
        }
        .navigationTitle("Fax").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let data, current {
                if fax.fax.direction == .outgoing {
                    Menu {
                        ShareLink("Document", item: PhoneFaxPDF(data: data), preview: SharePreview("Fax.pdf"))
                        Button("Document and Transmission Report", systemImage: "doc.text") { shareReport(data) }
                            .accessibilityIdentifier("fax-report-share")
                    } label: { SwiftUI.Label("Share", systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("fax-receipt-share")
                } else {
                    ShareLink(item: PhoneFaxPDF(data: data), preview: SharePreview("Fax.pdf"))
                        .accessibilityIdentifier("fax-receipt-share")
                    Button("Mark Up and Return", systemImage: "pencil.tip.crop.circle") { beginMarkup(data) }
                        .disabled(fax.returnNumber == nil).accessibilityIdentifier("fax-receipt-return")
                }
            }
        }
        .sheet(item: $presentation, onDismiss: finishMarkup) { item in
            if current {
                switch item {
                case .markup(let file):
                    FaxNativePDF(file: file, editable: true, isCurrent: { current }, saved: { result in
                        guard current else { if case .success(let file) = result { file.discard() }; return }
                        switch result {
                        case .success(let file): editedCopy = file
                        case .failure: actionFailed = true
                        }
                    }, close: { presentation = nil }).ignoresSafeArea()
                case .returning(let document):
                    if let number = fax.returnNumber { PrivatePhoneFaxComposer(number: number, document: document, lineID: fax.lineID) }
                case .sharing(let document, let report):
                    FaxShareFiles(urls: [document.url, report.url])
                }
            }
        }
        .onChange(of: state.personalPresentationScope) { clearPrivateDocuments() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clearPrivateDocuments() } }
        .task(id: ReadIdentity(scope: state.personalPresentationScope, revision: revision)) {
            data = nil; failed = false
            guard current, let owner = state.currentMemberIdentity else { return }
            do {
                let value = try await state.withPhoneAuthorization { try await $0.privatePhoneFaxDocument(fax, owner: owner) }
                guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                data = value
            } catch { if scope == state.personalPresentationScope, !Task.isCancelled { failed = true } }
        }
    }

    private func beginMarkup(_ data: Data) {
        guard current, fax.returnNumber != nil else { return }
        do {
            actionFailed = false; editedCopy = nil
            presentation = .markup(try FaxDocument.temporary(data: data, name: "Received Fax.pdf"))
        } catch { actionFailed = true }
    }
    private func finishMarkup() {
        defer { editedCopy = nil }
        guard current, let editedCopy else { return }
        do {
            let file = try FileHandle(forReadingFrom: editedCopy.url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: FaxDocument.maximumSourceBytes + 1) ?? Data()
            guard !bytes.isEmpty, bytes.count <= FaxDocument.maximumSourceBytes else { throw FaxDocumentError.unavailable }
            actionFailed = false
            presentation = .returning(FaxDocumentSeed(scope: scope, data: bytes, subject: "Return fax"))
        } catch { actionFailed = true }
    }
    private func shareReport(_ data: Data) {
        guard current else { return }
        do {
            actionFailed = false
            let document = try FaxDocument.temporary(data: data, name: "Fax.pdf")
            let report = try FaxDocument.temporary(data: FaxDocument.transmissionReport(fax), name: "Fax Transmission Report.pdf")
            presentation = .sharing(document, report)
        } catch { actionFailed = true }
    }
    private func clearPrivateDocuments() {
        data = nil; presentation = nil; editedCopy = nil
    }
}

private struct PhoneFaxPDF: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .pdf) { $0.data }
    }
}

private struct PhoneFaxPDFView: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView(); view.autoScales = true; view.document = PDFDocument(data: data); return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
}
