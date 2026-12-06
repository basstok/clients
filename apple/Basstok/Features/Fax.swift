import CoreGraphics
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers



enum FaxDocumentError: Error { case unavailable }

enum FaxDocument {
    static let maximumSourceBytes = 20 * 1024 * 1024
    private static let gate = NSLock()

    static func prepare(_ url: URL) async throws -> [FaxPageInput] {
        let work = Task.detached(priority: .userInitiated) { try render(url) }
        return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
    }

    private static func render(_ url: URL) throws -> [FaxPageInput] {
        guard gate.try() else { throw FaxDocumentError.unavailable }
        defer { gate.unlock() }
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumSourceBytes + 1) ?? Data()
        guard !data.isEmpty, data.count <= maximumSourceBytes,
              let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              document.isUnlocked, document.allowsPrinting, (1...20).contains(document.numberOfPages) else {
            throw FaxDocumentError.unavailable
        }
        var result: [FaxPageInput] = []
        var total = 0
        for index in 1...document.numberOfPages {
            try Task.checkCancellation()
            let page = try autoreleasepool { () throws -> FaxPageInput in
                guard let page = document.page(at: index) else { throw FaxDocumentError.unavailable }
                let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
                let rotation = ((page.rotationAngle % 360) + 360) % 360
                guard [0, 90, 180, 270].contains(rotation), !box.isNull,
                      box.origin.x.isFinite, box.origin.y.isFinite,
                      box.width.isFinite, box.height.isFinite,
                      box.width >= 1, box.height >= 1, box.width <= 14_400, box.height <= 14_400 else {
                    throw FaxDocumentError.unavailable
                }
                let turned = rotation == 90 || rotation == 270
                let displayWidth = turned ? box.height : box.width
                let displayHeight = turned ? box.width : box.height
                let rows = ceil(1728 * displayHeight / displayWidth * 77 / 80.4)
                guard (1...5000).contains(rows), total + Int(rows) * 216 <= 16 * 1024 * 1024 else {
                    throw FaxDocumentError.unavailable
                }
                let height = Int(rows)
                guard let context = CGContext(data: nil, width: 1728, height: height,
                    bitsPerComponent: 8, bytesPerRow: 1728, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue), let buffer = context.data else { throw FaxDocumentError.unavailable }
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 1728, height: height))
                context.scaleBy(x: 1728 / displayWidth, y: CGFloat(height) / displayHeight)
                let rect = CGRect(x: 0, y: 0, width: displayWidth, height: displayHeight)
                context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
                context.clip(to: box)
                context.drawPDFPage(page)
                context.flush()
                let gray = buffer.assumingMemoryBound(to: UInt8.self)
                var pixels = Data(count: 216 * height)
                for row in 0..<height {
                    try Task.checkCancellation()
                    for column in 0..<1728 where gray[row * 1728 + column] < 128 {
                        pixels[row * 216 + column / 8] |= UInt8(128 >> (column % 8))
                    }
                }
                withExtendedLifetime(context) {}
                return FaxPageInput(width: 1728, height: height, resolution: .fine, pixels: pixels)
            }
            total += page.pixels.count
            result.append(page)
        }
        try Task.checkCancellation()
        return result
    }

    static func preview(_ page: FaxPageInput) -> CGImage? {
        guard page.isValid else { return nil }
        let data = page.pixels.map { ~$0 }
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: page.width, height: page.height, bitsPerComponent: 1, bitsPerPixel: 1,
            bytesPerRow: page.width / 8, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

@MainActor @Observable
final class FaxSendDraft {
    struct Submission {
        let id: String
        let input: FaxSendInput
        let senderNumbers: [String]
    }

    private(set) var chatID: ChatLocator?
    private(set) var scope: PersonalPresentation.Scope?
    var pages: [FaxPageInput] = []
    var cover: FaxCoverPage?
    var documentName = ""
    var transmissionPages: [FaxPageInput] { cover.map { [$0.page] + pages } ?? pages }
    var preparing = false
    private(set) var submission: Submission?
    var attempted: Bool { submission != nil }
    var outcome: MessageFax?
    var sending = false
    var status: String?
    var operation: Task<Void, Never>?
    private(set) var generation = UUID()

    func bind(chatID: ChatLocator, scope: PersonalPresentation.Scope) {
        guard self.chatID != chatID || self.scope != scope else { return }
        clear()
        self.chatID = chatID
        self.scope = scope
    }

    func clear() {
        generation = UUID(); operation?.cancel(); operation = nil
        pages = []; cover = nil; documentName = ""; preparing = false; submission = nil; outcome = nil; sending = false; status = nil
        chatID = nil; scope = nil
    }

    func canSend(to recipient: String, checkingConnection: Bool, voiceActive: Bool) -> Bool {
        !attempted && !sending && !preparing && !checkingConnection && !voiceActive &&
            !pages.isEmpty && SIPMessageInput.validRecipient(recipient)
    }

    func beginSend(input: FaxSendInput, senderNumbers: [String]) -> Submission? {
        guard chatID != nil, scope != nil, !attempted, !preparing, input.isValid else { return nil }
        let submission = Submission(id: UUID().uuidString.lowercased(), input: input, senderNumbers: senderNumbers)
        self.submission = submission; sending = true; status = nil
        return submission
    }
}

enum PhoneFaxDocumentPicker: Equatable { case pdf, scan }

struct PhoneDocumentMenu: View {
    var title = "Document"
    var fillsRow = false
    let choose: (PhoneFaxDocumentPicker) -> Void

    var body: some View {
        Menu {
            Button(localized("Scan document"), systemImage: "doc.text.viewfinder") { choose(.scan) }
                .disabled(!DocumentScanView.isSupported).accessibilityIdentifier("fax-scan")
            Button(localized("Choose PDF"), systemImage: "doc") { choose(.pdf) }
                .accessibilityIdentifier("fax-choose-file")
        } label: {
            SwiftUI.Label(localized(title), systemImage: "paperclip")
                .frame(maxWidth: fillsRow ? .infinity : nil, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless).frame(minHeight: 44)
        .accessibilityIdentifier("fax-choose-document")
    }
}

struct PhoneFaxContext {
    let number: Binding<String>
    let faxMode: Binding<Bool>
    let draft: FaxSendDraft
    let documentPicker: Binding<PhoneFaxDocumentPicker?>
}

struct FaxSendView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let chatID: ChatLocator
    let embedded: Bool
    let phone: PhoneFaxContext?
    private let initialRecipient: String
    @State private var calling: ChatCalling?
    @State private var senderNumbers: [String] = []
    @State private var localRecipient = ""
    @State private var draft: FaxSendDraft
    @State private var picking = false
    @State private var scanning = false
    @State private var pickerContext: UUID?
    @State private var pickerGeneration: UUID?
    @State private var connectionGeneration = UUID()
    @State private var needsConnection = false
    @State private var showsConnection = false
    @State private var checkingConnection = false
    @State private var connectionOperation: Task<Void, Never>?
    @State private var discardsDraft = false
    @FocusState private var recipientFocused: Bool
    @State private var contactSaving = PrivateContactPickerPresentation()

    init(chatID: ChatLocator, recipient: String = "", embedded: Bool = false, phone: PhoneFaxContext? = nil) {
        self.chatID = chatID
        self.embedded = embedded
        self.phone = phone
        initialRecipient = recipient
        _localRecipient = State(initialValue: recipient)
        _draft = State(initialValue: phone?.draft ?? FaxSendDraft())
    }

    private var enteredRecipient: String { phone?.number.wrappedValue ?? localRecipient }
    private var recipient: String {
        if let submitted = draft.submission { return submitted.input.recipient }
        if phone == nil, enteredRecipient.hasPrefix("sip:") { return enteredRecipient }
        return PhoneDialNumber(enteredRecipient,
            defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)).e164 ?? ""
    }
    private var recipientBinding: Binding<String> {
        if let submitted = draft.submission { return .constant(submitted.input.recipient) }
        return phone?.number ?? $localRecipient
    }
    private var displayedSenders: [String] {
        if let submitted = draft.submission { return submitted.senderNumbers }
        if let address = calling?.connection?.address { return PhoneCall.validNumber(address) ? [address] : [] }
        return senderNumbers
    }
    private var usesConnectedLine: Bool { draft.submission?.input.connectionID != nil || calling?.connection != nil }
    private var currentDraft: Bool { draft.chatID == chatID && draft.scope == state.personalPresentationScope }
    private var currentPicker: Bool {
        currentDraft && pickerGeneration == draft.generation && pickerContext == state.sessionAuthorizationContextID &&
            state.isAuthenticated && !state.accountPresentationUnavailable && !state.isChatUnavailable(chatID) && !voiceActive
    }
    private var voiceActive: Bool {
        guard let foreground = state.foregroundPhone else { return false }
        return foreground.call != nil || foreground.outgoingNumber != nil || foreground.cleanupFailed
    }

    private var composeContent: some View {
        let generation = draft.generation
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(localized("To:")).foregroundStyle(.secondary)
                    if draft.attempted {
                        Text(verbatim: PhoneCall.displayNumber(recipient)).textSelection(.enabled)
                            .accessibilityIdentifier("fax-attempt-recipient")
                        Spacer(minLength: 0)
                    } else {
                        TextField(localized("Fax number"), text: recipientBinding)
                            .keyboardType(phone == nil ? .numbersAndPunctuation : .phonePad)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($recipientFocused).accessibilityIdentifier("fax-recipient")
                        PhoneRecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
                            enabled: currentDraft && !draft.preparing && !voiceActive, action: .fax,
                            iconOnly: true, identifier: "fax-contact-picker",
                            prepare: { recipientFocused = false }, selected: { selected in
                                guard currentDraft, !draft.attempted, !draft.preparing, !voiceActive,
                                      let selected, let number = pickedPhoneNumber(selected),
                                      PhoneDialNumber(number, defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)).e164 != nil else { return }
                                recipientBinding.wrappedValue = number
                            })
                    }
                }
                .frame(minHeight: 44).disabled(voiceActive)
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(localized("From:")).foregroundStyle(.secondary)
                    if displayedSenders.count == 1, let sender = displayedSenders.first {
                        Text(verbatim: PhoneCall.displayNumber(sender)).textSelection(.enabled)
                            .accessibilityIdentifier("fax-from-number")
                    } else if displayedSenders.count > 1 {
                        Text(localized("Shared Basstok number"))
                    } else { Text(localized("Unavailable")).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                Divider()
                FaxDocumentAttachment(pages: Binding(get: { draft.pages }, set: { draft.pages = $0 }),
                    cover: Binding(get: { draft.cover }, set: { draft.cover = $0 }),
                    preparing: Binding(get: { draft.preparing }, set: { draft.preparing = $0 }),
                    status: Binding(get: { draft.status }, set: { draft.status = $0 }),
                    name: draft.documentName, readOnly: draft.attempted,
                    isCurrent: { currentDraft && draft.generation == generation && state.isAuthenticated && !state.accountPresentationUnavailable && !state.isChatUnavailable(chatID) && !voiceActive },
                    prefilledCover: .init(to: recipient, from: [state.member?.displayName,
                        displayedSenders.count == 1 ? displayedSenders.first : nil].compactMap { $0 }.joined(separator: " · ")),
                    choose: startPicker, remove: { removeDocument(generation: generation) })
                    .id(generation).disabled(voiceActive).padding(.vertical, 20)
                PrivateContactPickerStatus(model: contactSaving)
                if draft.sending {
                    ProgressView(localized("Sending fax…")).accessibilityIdentifier("fax-sending")
                } else if let status = draft.status {
                    Text(localized(status)).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("fax-status")
                }
                if usesConnectedLine {
                    Text(localized("Fax sending must be available for this number. Charges may apply."))
                        .font(.footnote).foregroundStyle(.secondary).padding(.top, 12)
                }
                connectionControls
            }
            .padding(.horizontal).frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier(phone == nil ? "fax-form" : "phone-fax-dial")
        .navigationTitle(localized(draft.attempted ? "Fax" : "Send Fax"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !draft.attempted {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Send"), systemImage: "arrow.up", action: send)
                        .labelStyle(.iconOnly)
                        .disabled(!draft.canSend(to: recipient, checkingConnection: checkingConnection, voiceActive: voiceActive))
                        .accessibilityIdentifier("fax-send")
                }
            }
            if phone == nil && !embedded {
                ToolbarItem(placement: draft.attempted ? .confirmationAction : .cancellationAction) {
                    Button(localized(draft.attempted ? "Done" : "Cancel")) {
                        if draft.attempted { finish() }
                        else if hasDraft { discardsDraft = true }
                        else { dismiss() }
                    }
                    .disabled(draft.sending).accessibilityIdentifier("fax-close")
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(localized("Done")) { recipientFocused = false }
            }
        }
        .interactiveDismissDisabled(hasDraft || draft.sending)
    }

    @ViewBuilder private var connectionControls: some View {
        if needsConnection && !draft.attempted {
            Section {
                if calling?.faxSendingAvailable == true {
                    Text(localized("Ready to send. Review your document, then choose Send fax."))
                } else {
                    Text(localized("Your document stays here while you set up fax sending."))
                    if calling?.connection != nil {
                        Text(localized("Fax sending is unavailable. Check phone settings and try again."))
                    }
                    Button(localized("Phone settings")) { showsConnection = true }
                        .accessibilityIdentifier("fax-connect")
                    Button(localized("Check connection")) { refreshConnection() }
                        .disabled(checkingConnection)
                        .accessibilityIdentifier("fax-check-connection")
                }
            } header: {
                if calling?.faxSendingAvailable != true { Text(localized("Connect to send")) }
            }
        }
    }

    var body: some View {
        let presentedGeneration = pickerGeneration
        let presentedContext = pickerContext
        Group {
            if currentDraft {
                composeContent
            } else { ProgressView().accessibilityLabel(localized("Loading")) }
        }
        .background(Color(uiColor: .systemBackground))
        .alert(localized("Discard this draft?"), isPresented: $discardsDraft) {
            Button(localized("Discard draft"), role: .destructive) { clear(); dismiss() }
            Button(localized("Keep writing"), role: .cancel) {}
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            guard currentPicker, pickerGeneration == presentedGeneration, pickerContext == presentedContext,
                  !draft.attempted, !draft.preparing else { return }
            switch result {
            case .success(let urls): if !urls.isEmpty { prepare(urls) }
            case .failure: draft.status = "Couldn’t open this document. Choose another PDF."
            }
        } onCancellation: {
            if pickerGeneration == presentedGeneration, pickerContext == presentedContext { cancelEmptyPicker() }
        }
        .sheet(isPresented: $scanning) {
            DocumentScanView(isCurrent: {
                scanning && currentPicker && pickerGeneration == presentedGeneration && pickerContext == presentedContext &&
                    !draft.attempted && !draft.preparing && !voiceActive
            }) { result in
                scanning = false
                guard currentPicker, pickerGeneration == presentedGeneration, pickerContext == presentedContext else {
                    if case .success(let file) = result { file?.discard() }
                    return
                }
                switch result {
                case .success(let file):
                    if let file { prepare([file.url], scan: file) }
                    else { cancelEmptyPicker() }
                case .failure(let error): draft.status = error.localizedDescription
                }
            }
        }
        .task(id: state.personalPresentationScope) {
            draft.bind(chatID: chatID, scope: state.personalPresentationScope)
            refreshConnection()
            if let picker = phone?.documentPicker.wrappedValue {
                phone?.documentPicker.wrappedValue = nil
                startPicker(picker)
            }
        }
        .sheet(isPresented: $showsConnection, onDismiss: { refreshConnection() }) {
            ChatCallingView(chatID: chatID, setupOnly: true)
        }
        .onDisappear {
            recipientFocused = false
            if phone != nil {
                connectionGeneration = UUID(); connectionOperation?.cancel(); checkingConnection = false
            }
        }
        .onChange(of: state.sessionAuthorizationContextID) { clear(); if phone == nil { dismiss() } }
        .onChange(of: state.unavailableChatIDs) { if state.isChatUnavailable(chatID) { clear(); if phone == nil { dismiss() } } }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clear(); if phone == nil { dismiss() } } }
    }

    private var hasDraft: Bool {
        !draft.attempted && (!draft.pages.isEmpty || draft.preparing || (!enteredRecipient.isEmpty && enteredRecipient != initialRecipient))
    }

    private func finish() {
        guard currentDraft else { return }
        if embedded {
            clear()
            if let phone { phone.documentPicker.wrappedValue = nil; phone.faxMode.wrappedValue = false; return }
            draft.bind(chatID: chatID, scope: state.personalPresentationScope)
            refreshConnection()
        } else { dismiss() }
    }

    private func clear() {
        draft.clear(); connectionGeneration = UUID(); connectionOperation?.cancel(); localRecipient = ""; calling = nil
        senderNumbers = []
        showsConnection = false; checkingConnection = false; picking = false; scanning = false
        pickerContext = nil; pickerGeneration = nil
    }

    private func startPicker(_ picker: PhoneFaxDocumentPicker) {
        guard currentDraft, !draft.attempted, !draft.preparing, !voiceActive else { return }
        recipientFocused = false
        pickerContext = state.sessionAuthorizationContextID; pickerGeneration = draft.generation
        switch picker {
        case .pdf: picking = true
        case .scan: scanning = true
        }
    }

    private func cancelEmptyPicker() {
        guard currentPicker, !draft.preparing, !draft.attempted, draft.pages.isEmpty, let generation = pickerGeneration else { return }
        removeDocument(generation: generation)
    }

    private func removeDocument(generation: UUID) {
        guard currentDraft, draft.generation == generation, !draft.attempted else { return }
        draft.clear(); draft.bind(chatID: chatID, scope: state.personalPresentationScope)
        phone?.documentPicker.wrappedValue = nil
        refreshConnection()
    }

    private func prepare(_ urls: [URL], scan: ScannedDocument? = nil) {
        guard currentDraft, !draft.attempted, !draft.preparing, !voiceActive else { scan?.discard(); return }
        let previousName = draft.documentName
        if draft.pages.isEmpty { draft.documentName = urls.count == 1 ? urls[0].lastPathComponent : "Fax.pdf" }
        draft.status = nil; draft.preparing = true
        let admitted = draft.generation
        draft.operation = Task {
            defer { scan?.discard(); if draft.generation == admitted { draft.preparing = false; draft.operation = nil } }
            do {
                let prepared = try await FaxDocument.appending(urls, to: draft.pages, cover: draft.cover)
                guard draft.generation == admitted, currentDraft, !Task.isCancelled else { return }
                draft.documentName = draft.pages.isEmpty && urls.count == 1 ? urls[0].lastPathComponent : "Fax.pdf"
                draft.pages = prepared
            } catch {
                guard draft.generation == admitted, currentDraft, !Task.isCancelled else { return }
                draft.documentName = previousName
                draft.status = "Couldn’t add these pages. Keep the complete fax within 20 pages and 16 MB. Your previous pages are still here."
            }
        }
    }

    private func refreshConnection() {
        guard currentDraft, !draft.preparing, !draft.attempted, !checkingConnection else { return }
        checkingConnection = true
        let admitted = connectionGeneration
        let context = state.sessionAuthorizationContextID
        connectionOperation = Task {
            defer { if connectionGeneration == admitted { checkingConnection = false } }
            do {
                let value = try await state.chatCalling(chatID: chatID)
                guard connectionGeneration == admitted, currentDraft, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                calling = value
                if value.connection == nil, state.memberSafety?.canUseManagedPhone == true {
                    let numbers = (try? await state.callingSenderNumbers(fax: true)) ?? []
                    guard connectionGeneration == admitted, currentDraft, context == state.sessionAuthorizationContextID, !Task.isCancelled,
                          state.isAuthenticated, !state.isChatUnavailable(chatID) else { return }
                    senderNumbers = numbers
                } else { senderNumbers = [] }
            } catch {
                guard connectionGeneration == admitted, currentDraft, context == state.sessionAuthorizationContextID, !Task.isCancelled else { return }
                calling = nil
                if state.isChatUnavailable(chatID) || !state.isAuthenticated { clear(); if phone == nil { dismiss() } }
                else if needsConnection { draft.status = "Couldn’t update phone status. Refresh status before making changes." }
            }
        }
    }

    private func send() {
        guard currentDraft, state.isAuthenticated, !state.accountPresentationUnavailable, !state.isChatUnavailable(chatID),
              draft.canSend(to: recipient, checkingConnection: checkingConnection, voiceActive: voiceActive) else { return }
        guard let calling, calling.faxSendingAvailable else {
            needsConnection = true
            refreshConnection()
            return
        }
        let input = FaxSendInput(connectionID: calling.connection?.connectionID, recipient: recipient, pages: draft.transmissionPages)
        guard input.isValid else {
            draft.status = "Enter a phone number with its country code."
            return
        }
        let senders = displayedSenders
        let admitted = draft.generation
        draft.sending = true
        draft.operation = Task {
            defer { if draft.generation == admitted { draft.sending = false; draft.operation = nil } }
            guard draft.generation == admitted, currentDraft, !Task.isCancelled else { return }
            guard !voiceActive else {
                draft.status = "Finish the call before sending this document."
                return
            }
            guard let submission = draft.beginSend(input: input, senderNumbers: senders) else { return }
            do {
                let value = try await state.sendFax(chatID: chatID, id: submission.id, input: submission.input)
                guard draft.generation == admitted, currentDraft, !Task.isCancelled else { return }
                draft.outcome = value.fax
                switch value.fax?.status {
                case .delivered: draft.status = "Fax delivered."
                case .failed: draft.status = "Fax failed. Check this Chat for details."
                default: draft.status = "Fax delivery is unconfirmed. Check with the recipient before sending another fax."
                }
            } catch {
                guard draft.generation == admitted, currentDraft, !Task.isCancelled else { return }
                draft.status = "The result could not be confirmed. Check this Chat before sending another fax."
            }
        }
    }
}
