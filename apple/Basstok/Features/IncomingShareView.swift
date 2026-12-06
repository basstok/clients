import CoreGraphics
import Observation
import Social
import SwiftUI
import UIKit

@MainActor @Observable
final class IncomingSharePresentation {
    enum Phase: Equatable { case loading, choosing, reviewing, sending, sent, unavailable, failed }
    enum Recipient: Equatable { case unreviewed, myself, chat(IncomingShareChat) }
    private(set) var phase = Phase.loading
    private(set) var chats: [IncomingShareChat] = []
    private(set) var recipient = Recipient.unreviewed
    var selected: IncomingShareChat? { if case .chat(let chat) = recipient { chat } else { nil } }
    var recipientTitle: String {
        switch recipient {
        case .unreviewed: localized("Choose a recipient")
        case .myself: localized("{0} (You)", context.memberName)
        case .chat(let chat): chat.label(for: context.owner)
        }
    }
    var canSend: Bool {
        phase == .reviewing && recipient != .unreviewed && payload != nil &&
            text.utf8.count <= IncomingSharePayload.maximumTextBytes &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || payload?.file != nil)
    }
    private(set) var nextOffset: UInt64?
    private(set) var busy = false
    private(set) var people: [IncomingSharePerson] = []
    private(set) var peopleCursor: String?
    private(set) var peopleBusy = false
    private(set) var peopleFailed = false
    var query = "" {
        didSet {
            var bounded = String(query.prefix(256))
            while bounded.utf8.count > 256 { bounded.removeLast() }
            if query != bounded { query = bounded }
            peopleTask?.cancel(); people = []; peopleCursor = nil; peopleFailed = false; peopleBusy = false
        }
    }
    private(set) var payload: IncomingSharePayload?
    var text = ""
    private let client: IncomingShareClient
    let context: IncomingShareContext
    private var task: Task<Void, Never>?
    private var peopleTask: Task<Void, Never>?
    private var generation = UUID()
    init(context: IncomingShareContext, client: IncomingShareClient) { self.context = context; self.client = client }

    func load(_ payload: IncomingSharePayload, caption: String? = nil) {
        self.payload = payload; text = payload.text
        // Preserve an actually supplied plain caption/title once, alongside the
        // prepared URL/text. Subsequent native editing is the exact Message body.
        if let caption, !caption.isEmpty, !caption.contains("\0"), caption.utf8.count <= IncomingSharePayload.maximumTextBytes,
           !caption.utf8.elementsEqual(payload.text.utf8) {
            let initial = payload.text.isEmpty ? caption : caption + "\n" + payload.text
            if initial.utf8.count <= IncomingSharePayload.maximumTextBytes { text = initial }
        }
        task = Task {
            do { try await client.validateOwner(); await page() }
            catch { close(); phase = .unavailable }
        }
    }
    func page() async {
        guard !busy else { return }; busy = true
        let ticket = generation
        defer { if ticket == generation { busy = false } }
        do {
            let page = try await client.chats(offset: nextOffset ?? 0)
            guard !Task.isCancelled, ticket == generation else { return }
            for chat in page.items where chat.form.type == "live" && (chat.participants.count > 1 || chat.title != nil) &&
                !chats.contains(where: { $0.id == chat.id }) { chats.append(chat) }
            if chats.count > 100 { chats.removeFirst(chats.count - 100) }
            nextOffset = page.nextOffset; phase = .choosing
        } catch { if ticket == generation { close(); phase = .unavailable } }
    }
    func review(_ chat: IncomingShareChat?) {
        guard phase == .choosing, !busy else { return }
        let ticket = generation; busy = true
        task = Task {
            do {
                let current: IncomingShareChat?
                if let chat { current = try await client.authorize(chat) } else { current = nil }
                try await client.check()
                guard !Task.isCancelled, ticket == generation else { return }
                recipient = current.map(Recipient.chat) ?? .myself; busy = false; phase = .reviewing
            } catch { if ticket == generation { close(); phase = .unavailable } }
        }
    }
    func back() { guard phase == .reviewing else { return }; phase = .choosing }
    func finishRecipientChoice() {
        guard phase == .choosing else { return }
        // Back abandons in-flight selection/search, retaining the prior reviewed
        // destination (including an explicitly selected self) and unsent caption.
        generation = UUID(); task?.cancel(); peopleTask?.cancel(); task = nil; peopleTask = nil
        busy = false; peopleBusy = false
        if recipient != .unreviewed { phase = .reviewing }
    }
    func searchPeople(more: Bool = false) {
        peopleTask?.cancel()
        let query = query, cursor = more ? peopleCursor : nil, ticket = generation
        peopleBusy = true; peopleFailed = false
        peopleTask = Task {
            do {
                let page = try await client.recipients(query: query, cursor: cursor)
                guard !Task.isCancelled, ticket == generation, self.query == query, phase == .choosing else { return }
                if !more { people = [] }
                for person in page.items where person.member != context.owner {
                    if let index = people.firstIndex(where: { $0.id == person.id }) { people[index] = person } else { people.append(person) }
                }
                if people.count > 100 { people.removeFirst(people.count - 100) }
                peopleCursor = page.nextCursor; peopleBusy = false
            } catch {
                guard !Task.isCancelled, ticket == generation, self.query == query else { return }
                peopleBusy = false; peopleFailed = true; people = []
                if (error as? IncomingShareError) == .stale || (error as? IncomingShareError) == .rejected(401) { close() }
            }
        }
    }
    func review(_ person: IncomingSharePerson) {
        guard phase == .choosing, !busy else { return }
        let ticket = generation; busy = true
        task = Task {
            do {
                let current = try await client.authorize(person)
                guard !Task.isCancelled, ticket == generation else { return }
                recipient = .chat(current); busy = false; phase = .reviewing
            } catch { if ticket == generation { close() } }
        }
    }
    func send() {
        guard canSend, let payload else { return }
        let ticket = generation, body = text, selected = selected
        phase = .sending
        task = Task {
            do {
                try await client.send(payload, body: body, chat: selected)
                guard !Task.isCancelled, ticket == generation else { return }
                payload.discard(); self.payload = nil; text = ""; chats = []; phase = .sent
            } catch {
                guard ticket == generation else { return }
                if (error as? IncomingShareError) == .stale { close(); phase = .unavailable }
                else { payload.discard(); self.payload = nil; text = ""; chats = []; phase = .failed }
            }
        }
    }
    func close() {
        generation = UUID(); task?.cancel(); peopleTask?.cancel(); task = nil; peopleTask = nil; payload?.discard(); payload = nil
        people = []; peopleCursor = nil; peopleBusy = false; peopleFailed = false
        text = ""; chats = []; recipient = .unreviewed; nextOffset = nil; busy = false; phase = .unavailable
    }
}

// The extension and DEBUG app fixture
// use the same public native composition controller. Apple's action is Post.
struct IncomingShareView: UIViewControllerRepresentable {
    let model: IncomingSharePresentation
    let close: () -> Void
    func makeUIViewController(context: Context) -> IncomingShareComposeController {
        let controller = IncomingShareComposeController()
        controller.configure(model, close: close)
        return controller
    }
    func updateUIViewController(_ controller: IncomingShareComposeController, context: Context) {}
    static func dismantleUIViewController(_ controller: IncomingShareComposeController, coordinator: ()) { controller.finish() }
}

class IncomingShareComposeController: SLComposeServiceViewController {
    private(set) var model: IncomingSharePresentation?
    private var closeAction: (() -> Void)?
    private var closed = false
    private var picker: UIViewController?
    private var result: UIViewController?
    private let preview = IncomingShareNativePreview(frame: .zero)
    private var previewFile: IncomingShareFile?
    private var previewTask: Task<Void, Never>?
    private lazy var destination: SLComposeSheetConfigurationItem = {
        let item = SLComposeSheetConfigurationItem()!
        item.title = localized("To"); item.value = localized("Choose a recipient")
        item.tapHandler = { [weak self] in self?.chooseRecipient() }
        return item
    }()
    private lazy var sender: SLComposeSheetConfigurationItem = {
        let item = SLComposeSheetConfigurationItem()!
        item.title = localized("From"); item.value = ""
        // This extension uses one captured identity. It offers no Account switch.
        return item
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = localized("Send to Basstok")
        textView.accessibilityLabel = localized("Message"); textView.accessibilityIdentifier = "share-message"
        textView.isEditable = false
        placeholder = localized("Message")
        validateContent()
    }
    func configure(_ model: IncomingSharePresentation, close: @escaping () -> Void) {
        guard self.model == nil, !closed else { return }
        loadViewIfNeeded()
        self.model = model; closeAction = close
        // Use the supported title, with the full immutable identity also exposed
        // on the public text view for VoiceOver and in the recipient picker.
        title = model.context.memberName + " · " + model.context.accountName
        textView.accessibilityHint = localized("From: {0}. Account: {1}",
            model.context.memberName, model.context.accountName)
        textView.text = model.text
        observeModel()
    }
    override func configurationItems() -> [Any]! { [destination, sender] }
    override func loadPreviewView() -> UIView! { preview }
    override func isContentValid() -> Bool {
        guard let model, !closed, result == nil else { return false }
        if model.phase == .choosing || model.phase == .reviewing {
            let caption = textView?.text ?? ""
            if model.text != caption { model.text = caption }
        }
        return model.canSend || model.phase == .sending
    }
    override func didSelectPost() {
        // Never call super: the request stays foreground-owned until the model
        // reports its actual result. No transport or retry lives in this adapter.
        guard isContentValid(), let model, model.canSend else { return }
        model.send()
    }
    override func didSelectCancel() { finish() }
    func setCloseAction(_ action: @escaping () -> Void) { closeAction = action }
    func finish() {
        guard !closed else { return }; closed = true
        previewTask?.cancel(); previewTask = nil; previewFile = nil; preview.clear()
        model?.close()
        if isViewLoaded { textView.text = ""; textView.isEditable = false; validateContent() }
        let action = closeAction; closeAction = nil; action?()
    }
    // Also usable before a selected context is available; no fabricated model.
    func preparationFailed(_ failure: IncomingSharePreparationFailure, close: @escaping () -> Void) {
        guard !closed else { return }; closeAction = close
        showResult(failure: failure)
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Pushing a public configuration screen is ordinary navigation, not
        // closure of the extension or loss of the selected file's lifetime.
        if isBeingDismissed || navigationController?.isBeingDismissed == true { finish() }
    }
    private func chooseRecipient() {
        guard let model, !closed, picker == nil, result == nil,
              model.phase == .choosing || model.phase == .reviewing else { return }
        _ = isContentValid()
        model.back()
        let picker = UIHostingController(rootView: IncomingShareRecipientPicker(model: model, back: { [weak self] in
            self?.recipientPickerDidDisappear()
        }).environment(\.locale, AppLocalization.locale).environment(\.layoutDirection, .leftToRight))
        picker.title = localized("To")
        // A scrolling configuration page needs its own preferred height; it
        // must not inherit the compact text composer's card height.
        picker.preferredContentSize = CGSize(width: 0,
            height: view.window?.safeAreaLayoutGuide.layoutFrame.height ?? view.bounds.height)
        self.picker = picker
        pushConfigurationViewController(picker)
        validateContent()
    }
    func returnFromRecipients() {
        guard !closed, let model, picker != nil else { return }
        model.finishRecipientChoice()
        picker = nil
        popConfigurationViewController()
        validateContent()
    }
    func recipientPickerDidDisappear() {
        // The native Back action already popped its configuration screen.
        // Reconcile the editing state without asking UIKit to pop a second time.
        guard !closed, let model, picker != nil else { return }
        picker = nil
        model.finishRecipientChoice()
        validateContent()
    }
    private func observeModel() {
        guard !closed, let model else { return }
        withObservationTracking {
            destination.value = model.recipientTitle
            destination.valuePending = false
            sender.value = model.context.memberName + " · " + model.context.accountName
            sender.valuePending = false
            textView.isEditable = model.phase == .choosing || model.phase == .reviewing
            // The public composer observes these item properties itself. The
            // item set is fixed; reloading it during selection/navigation would
            // unnecessarily replace a row while UIKit is animating that row.
            updatePreview(model.payload?.file)
            if model.phase == .reviewing, picker != nil { returnFromRecipients() }
            if [.sent, .failed, .unavailable].contains(model.phase) {
                if picker != nil { returnFromRecipients() }
                showResult()
            }
            validateContent()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeModel() }
        }
    }
    private func updatePreview(_ file: IncomingShareFile?) {
        guard file != previewFile else { return }
        previewTask?.cancel(); previewFile = file
        guard let file else { preview.clear(); return }
        preview.show(file)
        previewTask = Task { [weak self] in
            let image = await IncomingSharePhotoPreview.load(file) { [weak self] in
                guard let self else { return false }
                return !self.closed && self.result == nil && self.model?.payload?.file == file
            }
            guard !Task.isCancelled, let self, !self.closed, self.model?.payload?.file == file, let image else { return }
            self.preview.show(file, image: image)
        }
    }
    private func showResult(failure: IncomingSharePreparationFailure? = nil) {
        guard result == nil, !closed else { return }
        previewTask?.cancel(); preview.clear(); textView.text = ""; textView.isEditable = false
        destination.value = localized("Unavailable"); destination.valuePending = false
        let controller = UIHostingController(rootView: IncomingShareResultView(model: model, failure: failure,
            close: { [weak self] in self?.finish() })
            .environment(\.locale, AppLocalization.locale).environment(\.layoutDirection, .leftToRight))
        // Own only this result child. Do not inspect or alter SLCompose's private
        // hierarchy, navigation items or Post/Cancel controls.
        addChild(controller); view.addSubview(controller.view)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor), controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        controller.view.accessibilityViewIsModal = true
        controller.didMove(toParent: self); result = controller
        validateContent()
    }
    deinit { previewTask?.cancel() }
}

private struct IncomingShareRecipientPicker: View {
    @Bindable var model: IncomingSharePresentation
    let back: () -> Void
    var body: some View {
        List {
            Section {
                Button(localized("{0} (You)", model.context.memberName)) { model.review(nil) }.accessibilityIdentifier("share-to-self")
            } footer: {
                Text(localized("From: {0}\nAccount: {1}", model.context.memberName, model.context.accountName))
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("share-from")
            }
            if !model.query.isEmpty { Section("People") {
                ForEach(model.people) { person in
                    Button(person.name) { model.review(person) }.accessibilityIdentifier("share-person-" + person.member.memberID)
                }
                if model.peopleBusy { ProgressView() }
                else if model.peopleFailed { Button("Try again") { model.searchPeople() } }
                else if model.peopleCursor != nil { Button("Load more people") { model.searchPeople(more: true) } }
            } } else { Section("People and chats") {
                ForEach(model.chats) { chat in
                    Button(chat.label(for: model.context.owner)) { model.review(chat) }.accessibilityIdentifier("share-chat-" + chat.chatID)
                }
                if model.nextOffset != nil {
                    Button("Load more") { Task { await model.page() } }.accessibilityIdentifier("share-more")
                }
            } }
        }
        .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people")
        .onSubmit(of: .search) { model.searchPeople() }
        .disabled(model.busy)
        .onDisappear(perform: back)
    }
}

private struct IncomingShareResultView: View {
    let model: IncomingSharePresentation?
    let failure: IncomingSharePreparationFailure?
    let close: () -> Void
    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView(localized(failure.title), systemImage: "square.and.arrow.up",
                        description: Text(localized(failure.message)))
                        .accessibilityIdentifier("share-preparation-" + failure.phase.rawValue)
                } else if let model {
                    switch model.phase {
                    case .sending: EmptyView()
                    case .sent: ContentUnavailableView("Message sent", systemImage: "checkmark.circle").accessibilityIdentifier("share-sent")
                    case .failed:
                        ContentUnavailableView("Sending wasn’t confirmed", systemImage: "exclamationmark.bubble",
                            description: Text("Check Messages in Basstok before sharing again. Nothing will be retried automatically."))
                            .accessibilityIdentifier("share-unconfirmed")
                    default:
                        ContentUnavailableView("Sharing unavailable", systemImage: "lock", description: Text("Open Basstok, then try sharing again."))
                            .accessibilityIdentifier("share-unavailable")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
            .navigationTitle("Send to Basstok").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(model?.phase == .sent || model?.phase == .failed ? localized("Done") : localized("Cancel"), action: close)
                    .accessibilityIdentifier("share-close")
            } }
        }
    }
}

private final class IncomingShareNativePreview: UIView {
    private let imageView = UIImageView()
    private let nameLabel = UILabel()
    private var hasFile = false
    override var intrinsicContentSize: CGSize { hasFile ? CGSize(width: 96, height: 96) : .zero }
    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFit
        nameLabel.font = .preferredFont(forTextStyle: .caption2); nameLabel.numberOfLines = 2
        nameLabel.adjustsFontForContentSizeCategory = true
        addSubview(imageView); addSubview(nameLabel)
        clear()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        let height = min(64, bounds.height)
        imageView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        nameLabel.frame = CGRect(x: 0, y: height + 4, width: bounds.width, height: max(0, bounds.height - height - 4))
    }
    func show(_ file: IncomingShareFile, image: CGImage? = nil) {
        hasFile = true; isHidden = false; isAccessibilityElement = true; nameLabel.text = file.name
        if let image {
            imageView.image = UIImage(cgImage: image, scale: CGFloat(max(image.width, image.height)) / 96, orientation: .up)
            accessibilityIdentifier = "share-photo-preview"; accessibilityLabel = localized("Photo: {0}", file.name)
            accessibilityTraits = .image
        } else {
            imageView.image = UIImage(systemName: file.mediaType.hasPrefix("image/") ? "photo" : "doc")
            accessibilityIdentifier = "share-file"; accessibilityLabel = file.name; accessibilityTraits = .staticText
        }
        invalidateIntrinsicContentSize()
    }
    func clear() {
        hasFile = false; isHidden = true; isAccessibilityElement = false; imageView.image = nil; nameLabel.text = nil
        accessibilityLabel = nil; invalidateIntrinsicContentSize()
    }
}

// The caller owns the presentation fence; the worker retains the original file
// lease and only returns a thumbnail while that same review is still current.
enum IncomingSharePhotoPreview {
    @MainActor static func load(_ file: IncomingShareFile, isCurrent: () -> Bool) async -> CGImage? {
        guard isCurrent(), !Task.isCancelled else { return nil }
        let decoding = Task.detached(priority: .utility) { try? file.photoThumbnail() }
        return await withTaskCancellationHandler {
            let thumbnail = await decoding.value
            guard isCurrent(), !Task.isCancelled else { return nil }
            return thumbnail
        } onCancel: { decoding.cancel() }
    }
}
