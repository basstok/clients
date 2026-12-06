import UIKit
import OSLog

// The actual extension principal class is the same native composer used by the
// app fixture. Preparation and the selected private credential remain here.
final class ShareViewController: IncomingShareComposeController {
    private static let preparationLog = Logger(subsystem: "com.basstok.app.share", category: "Preparation")
    private var operation: Task<Void, Never>?
    private var started = false
    private var completed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        setCloseAction { [weak self] in self?.complete() }
        NotificationCenter.default.addObserver(self, selector: #selector(closeHost), name: .NSExtensionHostDidEnterBackground, object: nil)
        begin()
    }
    private func begin() {
        guard !started else { return }; started = true
        operation = Task {
            do {
                let keychain = IncomingShareKeychain.configured
                let prepared = try await IncomingSharePreparation.load(extensionContext?.inputItems,
                    readContext: { try keychain?.read() })
                guard !Task.isCancelled, !completed else { prepared.payload.discard(); return }
                Self.preparationLog.info("Prepared share: \(prepared.diagnostic.summary, privacy: .public)")
                let client = IncomingShareClient(context: prepared.context, readContext: { try keychain?.read() })
                let model = IncomingSharePresentation(context: prepared.context, client: client)
                let items = extensionContext?.inputItems ?? []
                let suppliedText = items.count == 1 ? (items.first as? NSExtensionItem)?.attributedContentText : nil
                let caption = suppliedText.flatMap { $0.length <= IncomingSharePayload.maximumTextBytes ? $0.string : nil }
                model.load(prepared.payload, caption: caption)
                configure(model, close: { [weak self] in self?.complete() })
            } catch {
                guard !Task.isCancelled, !completed else { return }
                let failure = (error as? IncomingSharePreparationFailure) ?? IncomingSharePreparationFailure(
                    phase: .provider, category: .unavailable, diagnostic: .init())
                // Closed categories only; never log source text, paths, owners or credentials.
                Self.preparationLog.error("Share preparation failed: \(failure.summary, privacy: .public)")
                preparationFailed(failure, close: { [weak self] in self?.complete() })
            }
        }
    }
    @objc private func closeHost() { finish(); complete() }
    private func complete() {
        guard !completed else { return }; completed = true
        operation?.cancel(); operation = nil
        extensionContext?.completeRequest(returningItems: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }
}
