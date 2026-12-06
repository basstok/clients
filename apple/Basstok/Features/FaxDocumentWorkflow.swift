import PDFKit
import QuickLook
import SwiftUI
import UIKit

// These are disposable document presentations. The
// existing Engine receipt and immutable Asset remain the saved facts.
struct FaxDocumentSeed: Identifiable {
    let id = UUID()
    let scope: PersonalPresentation.Scope
    let data: Data
    var subject = ""
}

struct FaxCoverPage {
    struct Fields: Equatable {
        var to = ""
        var from = ""
        var subject = ""
        var note = ""
        var isValid: Bool {
            [to, from, subject].allSatisfy { $0.count <= 200 && !$0.contains(where: \.isNewline) } && note.count <= 2000
        }
    }
    let fields: Fields
    let page: FaxPageInput

    @MainActor static func prepare(_ fields: Fields) async throws -> Self {
        guard fields.isValid else { throw FaxDocumentError.unavailable }
        let data = try FaxDocument.textPDF(title: "Fax", rows: [
            ("To", fields.to), ("From", fields.from), ("Subject", fields.subject), ("Note", fields.note)
        ])
        let pages = try await FaxDocument.prepare(data: data)
        guard let page = pages.first, pages.count == 1 else { throw FaxDocumentError.unavailable }
        return Self(fields: fields, page: page)
    }
}

extension FaxDocument {
    static func validPages(_ pages: [FaxPageInput]) -> Bool {
        (1...20).contains(pages.count) && pages.allSatisfy(\.isValid) &&
            pages.reduce(0, { $0 + $1.pixels.count }) <= 16 * 1024 * 1024
    }

    static func prepare(data: Data) async throws -> [FaxPageInput] {
        let file = try temporary(data: data, name: "Fax.pdf")
        defer { file.discard() }
        return try await prepare(file.url)
    }

    static func appending(_ urls: [URL], to pages: [FaxPageInput], cover: FaxCoverPage?) async throws -> [FaxPageInput] {
        guard !urls.isEmpty, urls.count <= 20 else { throw FaxDocumentError.unavailable }
        var result = pages
        for url in urls {
            try Task.checkCancellation()
            result += try await prepare(url)
            guard validPages((cover.map { [$0.page] } ?? []) + result) else { throw FaxDocumentError.unavailable }
        }
        return result
    }

    static func temporary(data: Data, name: String) throws -> ScannedDocument {
        guard !data.isEmpty, data.count <= maximumSourceBytes else { throw FaxDocumentError.unavailable }
        let file = try ScannedDocument(directory: FileManager.default.temporaryDirectory, name: name)
        do {
            try data.write(to: file.url, options: [.atomic, .completeFileProtection])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.url.path)
        }
        catch { file.discard(); throw error }
        return file
    }

    // Reuse the existing one-bit fax raster for preview/Markup; no second PDF
    // parser, server renderer, or persistent copy of an incoming fax is needed.
    @MainActor static func pdf(_ pages: [FaxPageInput]) throws -> Data {
        guard validPages(pages) else { throw FaxDocumentError.unavailable }
        let images = try pages.map { page in
            guard let image = preview(page) else { throw FaxDocumentError.unavailable }
            return image
        }
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        let data = renderer.pdfData { context in
            for (page, image) in zip(pages, images) {
                let height = CGFloat(page.height) * 80.4 / 77 * 612 / CGFloat(page.width)
                let bounds = CGRect(x: 0, y: 0, width: 612, height: height)
                context.beginPage(withBounds: bounds, pageInfo: [:])
                UIImage(cgImage: image).draw(in: bounds)
            }
        }
        guard data.count <= maximumSourceBytes else { throw FaxDocumentError.unavailable }
        return data
    }

    @MainActor static func previewFile(pages: [FaxPageInput], cover: FaxCoverPage?, name: String) throws -> ScannedDocument {
        let safeName = String(URL(fileURLWithPath: name).lastPathComponent.prefix(50))
        let filename = safeName.isEmpty ? "Fax.pdf" : safeName.lowercased().hasSuffix(".pdf") ? safeName : safeName + ".pdf"
        return try temporary(data: pdf((cover.map { [$0.page] } ?? []) + pages), name: filename)
    }

    @MainActor static func textPDF(title: String, rows: [(String, String)]) throws -> Data {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12), .paragraphStyle: paragraph]
        let text = rows.map { $0.0 + ": " + $0.1 }
        let heights = text.map {
            ceil(($0 as NSString).boundingRect(with: CGSize(width: 516, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil).height)
        }
        guard heights.reduce(98, { $0 + $1 + 16 }) <= 744 else { throw FaxDocumentError.unavailable }
        return UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            (title as NSString).draw(at: CGPoint(x: 48, y: 48), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 24)])
            var y: CGFloat = 98
            for (text, height) in zip(text, heights) {
                (text as NSString).draw(in: CGRect(x: 48, y: y, width: 516, height: height), withAttributes: attributes)
                y += height + 16
            }
        }
    }

    @MainActor static func transmissionReport(_ record: PrivatePhoneFax) throws -> Data {
        guard record.isValid, record.fax.direction == .outgoing else { throw FaxDocumentError.unavailable }
        return try textPDF(title: "Fax transmission report", rows: [
            ("Destination", record.fax.to), ("From", record.fax.from),
            ("Submitted (UTC)", record.createdAt), ("Document pages", String(record.fax.pages)),
            ("Saved status", record.statusText), ("Reference", record.id),
            ("About this report", "This report shows the saved fax transport status. Document pages is the submitted document’s page count, not a count of pages read. It does not confirm that a person read or accepted the document.")
        ])
    }
}

// Quick Look owns the entire preview, Markup tools, signature UI, saving and
// sharing. createCopy is essential: canonical received originals are immutable.
struct FaxNativePDF: UIViewControllerRepresentable {
    let file: ScannedDocument
    var editable = false
    let isCurrent: () -> Bool
    var saved: (Result<ScannedDocument, any Error>) -> Void = { _ in }
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator; controller.delegate = context.coordinator
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done,
            primaryAction: UIAction { _ in close() })
        return UINavigationController(rootViewController: controller)
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {
        context.coordinator.parent = self
    }
    static func dismantleUIViewController(_ controller: UINavigationController, coordinator: Coordinator) {
        coordinator.active = false
        if let preview = controller.viewControllers.first as? QLPreviewController { preview.delegate = nil; preview.dataSource = nil }
    }

    @MainActor final class Coordinator: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
        var parent: FaxNativePDF
        var active = true
        init(_ parent: FaxNativePDF) { self.parent = parent }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { active && parent.isCurrent() ? 1 : 0 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            parent.file.url as NSURL
        }
        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode {
            active && parent.editable && parent.isCurrent() ? .createCopy : .disabled
        }
        func previewController(_ controller: QLPreviewController, didSaveEditedCopyOf previewItem: any QLPreviewItem, at modifiedContentsURL: URL) {
            guard active, parent.editable, parent.isCurrent() else { return }
            do {
                // Apple's URL is temporary and may be reused by a later save.
                // Retain our own protected copy before returning from its callback.
                let input = try FileHandle(forReadingFrom: modifiedContentsURL)
                defer { try? input.close() }
                let data = try input.read(upToCount: FaxDocument.maximumSourceBytes + 1) ?? Data()
                parent.saved(.success(try FaxDocument.temporary(data: data, name: "Fax.pdf")))
            } catch { parent.saved(.failure(error)) }
        }
    }
}

struct FaxShareFiles: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// Mail's compose attachment is the baseline: the document stays in the draft;
// tapping it opens public Quick Look. Page management is a secondary action.
struct FaxDocumentAttachment: View {
    @Binding var pages: [FaxPageInput]
    @Binding var cover: FaxCoverPage?
    @Binding var preparing: Bool
    @Binding var status: String?
    let name: String
    let readOnly: Bool
    let isCurrent: () -> Bool
    let prefilledCover: FaxCoverPage.Fields
    let choose: (PhoneFaxDocumentPicker) -> Void
    let remove: () -> Void
    @State private var preview: ScannedDocument?
    @State private var editingPages = false

    private var filename: String {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Fax.pdf" : title.lowercased().hasSuffix(".pdf") ? title : title + ".pdf"
    }
    private var count: Int { pages.count + (cover == nil ? 0 : 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !pages.isEmpty || cover != nil || preparing {
                HStack(alignment: .center, spacing: 12) {
                    Group {
                        if !pages.isEmpty || cover != nil {
                            Button(action: openPreview) { documentTile }
                                .buttonStyle(.plain)
                                .accessibilityHint(localized("Open the document in Quick Look."))
                                .accessibilityIdentifier("fax-document-preview")
                                .contextMenu { if !preparing { attachmentActions } }
                        } else { documentTile }
                    }
                    if preparing, !readOnly {
                        Button(localized("Remove Attachment"), systemImage: "xmark.circle.fill", action: remove)
                            .labelStyle(.iconOnly).foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("fax-cancel-preparation")
                    } else if !readOnly {
                        Menu { attachmentActions } label: {
                            SwiftUI.Label(localized("Attachment options"), systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityIdentifier("fax-document-options")
                    }
                }
            } else if !readOnly {
                PhoneDocumentMenu(title: "Add Attachment", choose: choose)
            }
        }
        .sheet(item: $preview) { file in
            FaxDocumentPreview(pages: $pages, cover: $cover, preparing: $preparing, status: $status,
                file: file, readOnly: readOnly || preparing, isCurrent: isCurrent, close: { preview = nil })
        }
        .navigationDestination(isPresented: $editingPages) {
            FaxDocumentReview(pages: $pages, cover: $cover, preparing: $preparing, status: $status,
                readOnly: readOnly, isCurrent: isCurrent, prefilledCover: prefilledCover,
                choose: choose, close: { editingPages = false })
                .navigationBarBackButtonHidden()
        }
        .onChange(of: isCurrent()) { _, current in
            if !current { preview = nil; editingPages = false }
        }
    }

    private var documentTile: some View {
        HStack(spacing: 12) {
            if let first = cover?.page ?? pages.first, let image = FaxDocument.preview(first) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(width: 56, height: 72).background(.white)
                    .overlay { Rectangle().stroke(Color(uiColor: .separator), lineWidth: 0.5) }
            } else {
                Image(systemName: "doc.richtext").font(.largeTitle).foregroundStyle(.secondary)
                    .frame(width: 56, height: 72)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: filename).foregroundStyle(.primary)
                    .lineLimit(2).accessibilityIdentifier("fax-document-name")
                Text(count == 0 ? localized("PDF document") : count == 1 ? localized("1 page") : localized("{0} pages", String(count)))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("fax-document-page-count")
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func openPreview() {
        guard isCurrent() else { return }
        do { preview = try FaxDocument.previewFile(pages: pages, cover: cover, name: filename) }
        catch { status = "Couldn’t open this document. Try again." }
    }

    @ViewBuilder private var attachmentActions: some View {
        Button(localized("Quick Look"), systemImage: "eye", action: openPreview)
        if !readOnly {
            Button(localized("Edit Pages"), systemImage: "doc.on.doc") { if isCurrent() { editingPages = true } }
                .accessibilityIdentifier("fax-document-edit-pages")
            PhoneDocumentMenu(title: "Add Pages", choose: choose)
            Button(localized("Remove Attachment"), systemImage: "trash", role: .destructive, action: remove)
                .accessibilityIdentifier("fax-remove-document")
        }
    }
}

private struct FaxDocumentPreview: View {
    @Binding var pages: [FaxPageInput]
    @Binding var cover: FaxCoverPage?
    @Binding var preparing: Bool
    @Binding var status: String?
    let file: ScannedDocument
    let readOnly: Bool
    let isCurrent: () -> Bool
    let close: () -> Void
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()

    var body: some View {
        Group {
            if isCurrent() {
                FaxNativePDF(file: file, editable: !readOnly, isCurrent: isCurrent,
                    saved: receiveEditedCopy, close: close).ignoresSafeArea()
            }
        }
        // Saving Markup may finish after Quick Look dismisses. Its bounded
        // preparation still belongs to the same current unsent draft.
    }

    private func receiveEditedCopy(_ result: Result<ScannedDocument, any Error>) {
        guard isCurrent(), !readOnly else { if case .success(let file) = result { file.discard() }; return }
        switch result {
        case .failure: status = "Couldn’t save these changes. Your previous document is still here."
        case .success(let file):
            let previous = operation
            previous?.cancel()
            let admitted = UUID(); generation = admitted; preparing = true
            operation = Task {
                defer { file.discard(); if generation == admitted, isCurrent() { preparing = false; operation = nil } }
                await previous?.value
                do {
                    let value = try await FaxDocument.prepare(file.url)
                    guard isCurrent(), generation == admitted, !Task.isCancelled else { return }
                    pages = value; cover = nil; status = nil
                } catch {
                    guard isCurrent(), generation == admitted, !Task.isCancelled else { return }
                    status = "Couldn’t prepare these changes. Your previous document is still here."
                }
            }
        }
    }
}

struct FaxDocumentReview: View {
    @Binding var pages: [FaxPageInput]
    @Binding var cover: FaxCoverPage?
    @Binding var preparing: Bool
    @Binding var status: String?
    let readOnly: Bool
    let isCurrent: () -> Bool
    let prefilledCover: FaxCoverPage.Fields
    let choose: (PhoneFaxDocumentPicker) -> Void
    let close: () -> Void
    @State private var preview: ScannedDocument?
    @State private var pageIDs: [UUID] = []
    @State private var editsCover = false

    var body: some View {
        List {
            if let cover {
                Section {
                    Button { editsCover = true } label: { SwiftUI.Label("Cover Page", systemImage: "doc.text") }
                        .disabled(readOnly || preparing).accessibilityIdentifier("fax-cover-edit")
                    if !readOnly {
                        Button("Remove Cover Page", role: .destructive) { if isCurrent() { self.cover = nil } }
                            .disabled(preparing).accessibilityIdentifier("fax-cover-remove")
                    }
                    Text(cover.fields.subject).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(pageIDs, id: \.self) { id in
                    if let index = pageIDs.firstIndex(of: id), pages.indices.contains(index) {
                        let page = pages[index]
                        Button { openPreview() } label: {
                            HStack(spacing: 16) {
                                if let image = FaxDocument.preview(page) {
                                    Image(decorative: image, scale: 1).resizable().interpolation(.none).scaledToFit()
                                        .frame(width: 64, height: 84).background(.white)
                                }
                                Text("Page \(index + 1)").foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                        }.accessibilityIdentifier("fax-document-page-\(index + 1)")
                    }
                }
                .onDelete { indices in
                    guard isCurrent(), !readOnly, !preparing else { return }
                    pages.remove(atOffsets: indices)
                    pageIDs.remove(atOffsets: indices)
                }
                .onMove { source, target in
                    guard isCurrent(), !readOnly, !preparing else { return }
                    pages.move(fromOffsets: source, toOffset: target)
                    pageIDs.move(fromOffsets: source, toOffset: target)
                }
                .deleteDisabled(readOnly || preparing).moveDisabled(readOnly || preparing)
            } header: { Text("\(pages.count + (cover == nil ? 0 : 1)) pages") }
            if !readOnly {
                Section {
                    PhoneDocumentMenu(title: "Add Pages", fillsRow: true, choose: choose).disabled(preparing)
                    if cover == nil {
                        Button("Add Cover Page", systemImage: "doc.badge.plus") { editsCover = true }
                            .disabled(preparing || pages.count >= 20).accessibilityIdentifier("fax-cover-add")
                    }
                }
            }
            if !pages.isEmpty {
                Section {
                    Button(readOnly ? "Preview Document" : "Preview and Mark Up", systemImage: "pencil.tip.crop.circle") { openPreview() }
                        .disabled(preparing).accessibilityIdentifier("fax-document-markup")
                }
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("fax-document-status") }
        }
        .navigationTitle("Document").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !readOnly { ToolbarItem(placement: .topBarTrailing) { EditButton().disabled(preparing).accessibilityIdentifier("fax-pages-edit") } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: close).accessibilityIdentifier("fax-preview-close")
            }
        }
        .sheet(isPresented: $editsCover) {
            NavigationStack {
                FaxCoverEditor(fields: cover?.fields ?? prefilledCover, isCurrent: isCurrent) { value in
                    guard isCurrent(), FaxDocument.validPages([value.page] + pages) else { return false }
                    cover = value; return true
                }
            }
        }
        .sheet(item: $preview) { file in
            FaxDocumentPreview(pages: $pages, cover: $cover, preparing: $preparing, status: $status,
                file: file, readOnly: readOnly, isCurrent: isCurrent, close: { preview = nil })
        }
        .onChange(of: pages.count, initial: true) { _, count in
            if pageIDs.count < count { pageIDs += (pageIDs.count..<count).map { _ in UUID() } }
            else if pageIDs.count > count { pageIDs.removeLast(pageIDs.count - count) }
        }
    }

    private func openPreview() {
        guard isCurrent(), !preparing else { return }
        do { preview = try FaxDocument.previewFile(pages: pages, cover: cover, name: "Fax.pdf") }
        catch { status = "Couldn’t open this document. Try again." }
    }
}

private struct FaxCoverEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var fields: FaxCoverPage.Fields
    let isCurrent: () -> Bool
    let saved: (FaxCoverPage) -> Bool
    @State private var busy = false
    @State private var failed = false
    var body: some View {
        Form {
            Section {
                TextField("To", text: $fields.to).accessibilityIdentifier("fax-cover-to")
                TextField("From", text: $fields.from).accessibilityIdentifier("fax-cover-from")
                TextField("Subject", text: $fields.subject).accessibilityIdentifier("fax-cover-subject")
            }
            Section("Note") { TextEditor(text: $fields.note).frame(minHeight: 140).accessibilityIdentifier("fax-cover-note") }
            if busy { ProgressView() }
            if failed { Text("Couldn’t add this cover page. Use shorter text and keep the fax within 20 pages.").foregroundStyle(.secondary) }
        }
        .disabled(busy).navigationTitle("Cover Page").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    busy = true; failed = false
                    Task {
                        defer { busy = false }
                        do {
                            let cover = try await FaxCoverPage.prepare(fields)
                            guard isCurrent(), !Task.isCancelled else { return }
                            if saved(cover) { dismiss() } else { failed = true }
                        } catch { if isCurrent() { failed = true } }
                    }
                }.disabled(busy || !fields.isValid).accessibilityIdentifier("fax-cover-save")
            }
        }
        .interactiveDismissDisabled(busy)
    }
}

// Only the actual Mailbox Email attachment call site opts into this action.
// Loading still uses the existing Asset reader and its publication fences.
struct FaxEmailAttachment: View {
    @Environment(AppState.self) private var state
    let reference: CanonicalReference
    let email: Email
    let mailbox: Mailbox
    @State private var document: FaxDocumentSeed?
    @State private var composing = false
    @State private var busy = false
    @State private var failed = false
    @State private var operation: Task<Void, Never>?
    private var current: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && mailbox.owner == state.currentMemberIdentity &&
            email.assets.contains(where: { $0.id == reference.id })
    }
    private var asset: Asset? { state.assetMetadata(reference.id, ownerAccountID: mailbox.owner.accountID) }
    var body: some View {
        VStack(alignment: .leading) {
            AttachmentLabel(reference: reference)
                .contextMenu {
                    if asset?.mediaType == "application/pdf", current {
                        Button("Send Fax", systemImage: "faxmachine", action: load)
                            .disabled(busy).accessibilityIdentifier("email-attachment-send-fax")
                    }
                }
            if busy { ProgressView() }
            if failed { Text("Couldn’t open this PDF for fax. Try again.").font(.footnote).foregroundStyle(.secondary) }
        }
        .sheet(isPresented: $composing, onDismiss: { document = nil }) {
            if let document { PrivatePhoneFaxComposer(document: document) }
        }
        .onChange(of: state.personalPresentationScope) { clear() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clear() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clear() } }
        .onChange(of: asset) { _, value in if value == nil || composing { clear() } }
        .onDisappear { operation?.cancel() }
    }
    private func clear() { operation?.cancel(); busy = false; composing = false; document = nil }
    private func load() {
        guard current, let asset, asset.mediaType == "application/pdf", !busy else { return }
        let scope = state.personalPresentationScope
        let access = state.personalPresentation.mailbox.mailboxAccessRevision
        let fence = state.presentationPublicationFence()
        busy = true; failed = false
        operation = Task {
            defer { if scope == state.personalPresentationScope { busy = false; operation = nil } }
            guard await state.loadAsset(id: asset.id, ownerAccountID: mailbox.owner.accountID, includePayload: true),
                  current, scope == state.personalPresentationScope, access == state.personalPresentation.mailbox.mailboxAccessRevision,
                  state.canPublishPresentation(fence), !Task.isCancelled,
                  self.asset == asset, let data = state.assetPayload(asset.id, ownerAccountID: mailbox.owner.accountID),
                  data.count <= FaxDocument.maximumSourceBytes else {
                if scope == state.personalPresentationScope, !Task.isCancelled { failed = true }
                return
            }
            document = FaxDocumentSeed(scope: scope, data: data, subject: asset.name); composing = true
        }
    }
}
