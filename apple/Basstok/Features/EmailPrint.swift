import SwiftUI
import UIKit
import UniformTypeIdentifiers
import PDFKit
import LinkPresentation


enum EmailShareError: LocalizedError, Equatable {
    case empty, tooManyEmails, tooLarge, unavailableEmail, sharingFailed

    var errorDescription: String? {
        switch self {
        case .empty: localized("There are no emails to share.")
        case .tooManyEmails: localized("Share up to 100 emails at a time. Select a smaller view.")
        case .tooLarge: localized("This selection is too large to share. Select fewer or shorter emails.")
        case .unavailableEmail: localized("Only available emails can be shared.")
        case .sharingFailed: localized("Sharing could not open. Try again.")
        }
    }
}

struct EmailShareRequest: Identifiable, Sendable {
    static let maximumEmails = 100
    static let maximumEmailBytes = 256 * 1024
    static let maximumSelectionBytes = 1024 * 1024

    let id = UUID()
    let authorization: UUID
    let title: String
    let text: String

    init(email: Email, mailbox: Mailbox, baseURL: URL?, authorization: UUID) throws {
        try self.init(emails: [email], mailbox: mailbox, baseURL: baseURL, authorization: authorization)
    }

    init(emails: [Email], mailbox: Mailbox, baseURL: URL?, authorization: UUID) throws {
        guard !emails.isEmpty else { throw EmailShareError.empty }
        guard emails.count <= Self.maximumEmails else { throw EmailShareError.tooManyEmails }
        var totalBytes = 0
        for email in emails {
            guard email.isValid(in: mailbox) else { throw EmailShareError.unavailableEmail }
            let bytes = email.body.utf8.count + email.sender.utf8.count + email.recipient.utf8.count + email.subject.utf8.count + 64
            guard bytes <= Self.maximumEmailBytes, bytes <= Self.maximumSelectionBytes - totalBytes else { throw EmailShareError.tooLarge }
            totalBytes += bytes
        }
        self.authorization = authorization
        title = localized(emails.count == 1 ? "Email" : "Emails in current view")
        let date = ISO8601DateFormatter()
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        text = title + "\n\n" + emails.map { email in
            let headers = [
                localized("From") + ": " + email.sender,
                localized("To") + ": " + email.recipient,
                localized("Date recorded") + ": " + date.string(from: email.recordedAt),
                localized("Subject") + ": " + email.subject
            ].joined(separator: "\n")
            let attachments = email.assets.isEmpty ? "" : "\n\n" + localized("Attachments are not included.")
            return headers + "\n\n" + String(memberMarkdown(email.body, baseURL: baseURL).characters) + attachments
        }.joined(separator: "\n\n────────────────────\n\n")
    }

    @MainActor func pdfData() throws -> Data {
        let renderer = EmailPDFRenderer()
        let formatter = UISimpleTextPrintFormatter(text: text)
        formatter.font = .systemFont(ofSize: 12)
        formatter.color = .black
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        let pages = renderer.numberOfPages
        guard (1...128).contains(pages) else { throw EmailShareError.tooLarge }
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: pages))
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: title]
        let data = UIGraphicsPDFRenderer(bounds: renderer.paperRect, format: format).pdfData { context in
            for page in 0..<pages {
                context.beginPage()
                renderer.drawPage(at: page, in: renderer.paperRect)
            }
        }
        guard data.count <= 8 * 1024 * 1024 else { throw EmailShareError.tooLarge }
        return data
    }

    @MainActor func shareConfiguration() throws -> UIActivityItemsConfiguration {
        let data = try pdfData()
        let provider = NSItemProvider(item: data as NSData, typeIdentifier: UTType.pdf.identifier)
        let filename = title + ".pdf"
        provider.suggestedName = filename
        let metadata = LPLinkMetadata()
        metadata.title = filename
        if let page = PDFDocument(data: data)?.page(at: 0) {
            let image = NSItemProvider(object: page.thumbnail(of: CGSize(width: 240, height: 320), for: .mediaBox))
            metadata.imageProvider = image
            metadata.iconProvider = image
        }
        let configuration = UIActivityItemsConfiguration(itemProviders: [provider])
        configuration.metadataProvider = { key in key == .title ? filename : nil }
        configuration.perItemMetadataProvider = { index, key in
            guard index == 0 else { return nil }
            switch key {
            case .title: return filename
            case .linkPresentationMetadata: return metadata
            default: return nil
            }
        }
        return configuration
    }
}

@MainActor
private final class EmailPDFRenderer: UIPrintPageRenderer {
    override var paperRect: CGRect { CGRect(x: 0, y: 0, width: 612, height: 792) }
    override var printableRect: CGRect { paperRect.insetBy(dx: 36, dy: 36) }
}

struct MailboxShareButton: View {
    private struct Selection: Identifiable {
        let request: EmailShareRequest
        let scope: PersonalPresentation.Scope
        let configuration: UIActivityItemsConfiguration
        var id: UUID { request.id }
    }

    @Environment(AppState.self) private var state
    let emails: [Email]
    let mailbox: Mailbox
    var individualEmail: Email?
    var title = localized("Share email")
    @State private var selection: Selection?
    @State private var failure: EmailShareError?

    private var hasAccess: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && mailbox.owner == state.currentMemberIdentity
    }

    var onFailure: (String?) -> Void = { _ in }

    var body: some View {
        Menu {
            if let individualEmail {
                Button(localized("Share email"), systemImage: "square.and.arrow.up") { prepare([individualEmail]) }
            }
            Button(localized("Share thread"), systemImage: "square.and.arrow.up") { prepare(emails) }
        } label: { Image(systemName: "square.and.arrow.up") }
        .accessibilityLabel(title)
        .disabled(!hasAccess || emails.isEmpty)
        .accessibilityHint(localized("Share the currently loaded emails as a PDF. Attachments are not included."))
        .sheet(item: $selection) { sharing in
            EmailShareSheet(request: sharing.request, configuration: sharing.configuration, authorization: state.sessionAuthorizationContextID,
                hasAccess: hasAccess && sharing.scope == state.personalPresentationScope) { result in
                guard selection?.id == sharing.id else { return }
                selection = nil
                if case .failure(let error) = result { failure = error }
            }
        }
        .onChange(of: failure?.localizedDescription) { _, value in onFailure(value) }
        .onChange(of: selection?.id) { _, value in if value != nil { failure = nil } }
        .onChange(of: state.personalPresentationScope) { selection = nil; failure = nil }
        .onChange(of: emails) { selection = nil; failure = nil }
        .onChange(of: hasAccess) { _, allowed in if !allowed { selection = nil; failure = nil } }
        .onDisappear { selection = nil }
    }

    private func prepare(_ emails: [Email]) {
        guard hasAccess else { return }
        do {
            let request = try EmailShareRequest(emails: emails, mailbox: mailbox, baseURL: state.connection?.baseURL,
                authorization: state.sessionAuthorizationContextID)
            selection = Selection(request: request, scope: state.personalPresentationScope, configuration: try request.shareConfiguration())
        } catch let error as EmailShareError { failure = error }
        catch { failure = .sharingFailed }
    }
}

@MainActor
struct EmailShareSheet: UIViewControllerRepresentable {
    let request: EmailShareRequest
    let configuration: UIActivityItemsConfiguration
    let authorization: UUID
    let hasAccess: Bool
    let completion: @MainActor (Result<Bool, EmailShareError>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(request: request, completion: completion)
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        context.coordinator.update(requestID: request.id, authorization: authorization, hasAccess: hasAccess)
        return context.coordinator.makeActivity(configuration: configuration)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        context.coordinator.update(requestID: request.id, authorization: authorization, hasAccess: hasAccess)
    }

    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: Coordinator) { coordinator.cancel() }

    @MainActor
    final class Coordinator {
        private var request: EmailShareRequest?
        private weak var activity: UIActivityViewController?
        private var completion: (@MainActor (Result<Bool, EmailShareError>) -> Void)?

        init(request: EmailShareRequest, completion: @escaping @MainActor (Result<Bool, EmailShareError>) -> Void) {
            self.request = request
            self.completion = completion
        }

        func makeActivity(configuration: UIActivityItemsConfiguration) -> UIActivityViewController {
            let allowed = request != nil && completion != nil
            let activity = UIActivityViewController(activityItemsConfiguration: allowed ? configuration : UIActivityItemsConfiguration(itemProviders: []))
            self.activity = activity
            activity.completionWithItemsHandler = { [weak self] _, completed, _, error in
                let result: Result<Bool, EmailShareError> = error == nil ? .success(completed) : .failure(.sharingFailed)
                Task { @MainActor [weak self] in self?.finish(result) }
            }
            return activity
        }

        func update(requestID: UUID, authorization: UUID, hasAccess: Bool) {
            guard let request else { return }
            if request.id != requestID || request.authorization != authorization || !hasAccess { cancel() }
        }

        func cancel() { finish(.success(false)) }

        private func finish(_ result: Result<Bool, EmailShareError>) {
            guard let completion else { return }
            self.completion = nil
            request = nil
            activity?.completionWithItemsHandler = nil
            activity?.activityItemsConfiguration = UIActivityItemsConfiguration(itemProviders: [])
            activity?.dismiss(animated: false)
            activity = nil
            Task { @MainActor in completion(result) }
        }
    }
}
