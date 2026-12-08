import QuickLook
import SwiftUI
import UIKit


struct PersonalCustodyOpening: Identifiable {
    let id = UUID()
    let selection: Selection
    let fence: AppState.PresentationPublicationFence

    enum Selection {
        case contribution(AuthoredContributionSelection)
        case conversation(ImportedOutletConversationPage.Item, ImportedOutletConversationPage)

        @MainActor func item(state: AppState, outlet: PersonalCustodyDestination) async throws -> PersonalCustodyItem {
            switch self {
            case let .contribution(selection):
                return try await state.currentPersonalContribution(selection, outlet: outlet)
            case let .conversation(conversation, page):
                let current = try await outlet.api.importedOutletConversations()
                guard current.importID == page.importID, current.sourceSHA256 == page.sourceSHA256 else {
                    throw PersonalCustodyHandoffError.revisionChanged
                }
                try await outlet.requireCurrent()
                return try PersonalCustodyItem(conversation: conversation, in: page)
            }
        }
    }

    @MainActor func permits(_ state: AppState) -> Bool {
        state.canUsePersonalCustody && state.canPublishPresentation(fence)
    }
}

struct ImportedCustodyConversations: View {
    @Environment(AppState.self) private var state
    @State private var fence: AppState.PresentationPublicationFence
    @State private var page: ImportedOutletConversationPage?
    @State private var cursor: String?
    @State private var request = UUID()
    @State private var failed = false
    @State private var loading = true

    init(fence: AppState.PresentationPublicationFence) {
        _fence = State(initialValue: fence)
    }

    private var current: Bool { state.canUsePersonalCustody && state.canPublishPresentation(fence) }

    var body: some View {
        List {
            if current {
                if failed {
                    Text(localized("Imported conversations are unavailable."))
                    Button(localized("Try again")) { load(nil) }
                } else if let page {
                    if page.items.isEmpty { Text(localized("No imported conversations")) }
                    ForEach(page.items) { item in
                        NavigationLink {
                            PersonalCustodyReviewView(opening: .init(selection: .conversation(item, page), fence: fence))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title?.nilIfEmpty ?? localized("Conversation"))
                                Text(localized("Messages: {0}", item.messageCount))
                                    .foregroundStyle(.secondary).font(.subheadline)
                            }
                        }
                        .accessibilityIdentifier("custody-conversation-\(item.id)")
                    }
                    if let next = page.nextAfter { Button(localized("Next")) { load(next) }.disabled(loading) }
                    if cursor != nil { Button(localized("First page")) { load(nil) }.disabled(loading) }
                    if loading { ProgressView() }
                } else { ProgressView() }
            }
        }
        .navigationTitle(localized("Imported conversations"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("imported-conversations")
        .task(id: request) {
            guard current else { return }
            let selection = request
            let after = cursor
            let previous = page
            defer { if selection == request { loading = false } }
            do {
                let outlet = try await state.personalCustodyOutlet()
                let result = try await outlet.api.importedOutletConversations(after: after)
                try await outlet.requireCurrent()
                guard current, selection == request, !Task.isCancelled else { return }
                if after != nil, let previous,
                   result.importID != previous.importID || result.sourceSHA256 != previous.sourceSHA256 {
                    throw PersonalCustodyHandoffError.revisionChanged
                }
                page = result
            } catch is CancellationError {
            } catch {
                if current, selection == request { page = nil; failed = true }
            }
        }
        .onChange(of: current) { _, allowed in if !allowed { page = nil } }
    }

    private func load(_ next: String?) {
        cursor = next
        failed = false
        loading = true
        if next == nil { page = nil }
        request = UUID()
    }
}

struct PersonalCustodyReviewView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let opening: PersonalCustodyOpening
    var showsDone = false

    private enum Copy {
        case receipt(PersonalCustodyReceipt)
        case unconfirmed(String)
    }

    @State private var outlet: PersonalCustodyDestination?
    @State private var item: PersonalCustodyItem?
    @State private var destinations: [PersonalCustodyDestination] = []
    @State private var reviewed: PersonalCustodyJourney?
    @State private var copy: Copy?
    @State private var loading = true
    @State private var operation: Task<Void, Never>?
    @State private var openingConversation = false
    @State private var failure: String?
    @State private var refresh = UUID()

    @State private var showsSignIn = false
    @State private var signInAttempt: UUID?
    @State private var address = ""
    @State private var email = ""
    @State private var link = ""

    private var current: Bool { opening.permits(state) }

    var body: some View {
        Form {
            if current {
                if let item, let outlet {
                    sourceSection(item, outlet: outlet)
                    if let reviewed { reviewedSection(reviewed) }
                    else { destinationChoices(outlet) }
                }
                if loading || operation != nil { ProgressView() }
                if let failure {
                    Section {
                        Text(failure).foregroundStyle(.secondary)
                            .accessibilityIdentifier("custody-error")
                        if item == nil, operation == nil {
                            Button(localized("Try again")) { refresh = UUID() }
                        }
                    }
                }
            }
        }
        .navigationTitle(localized("Keep a personal copy"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("personal-custody-review")
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Done")) { dismiss() }
                        .accessibilityIdentifier("close-personal-custody")
                }
            }
        }
        .task(id: refresh) { await load() }
        .onChange(of: state.custodyEmailLink) { _, pending in
            if let pending, let attempt = signInAttempt { completeSignIn(attempt, entry: pending) }
        }
        .onChange(of: operation == nil) { _, idle in
            if idle, let pending = state.custodyEmailLink, let attempt = signInAttempt {
                completeSignIn(attempt, entry: pending)
            }
        }
        .onChange(of: current) { _, allowed in
            if !allowed, !openingConversation { close() }
        }
        .onDisappear { if !openingConversation { close() } }
    }

    private func sourceSection(_ item: PersonalCustodyItem, outlet: PersonalCustodyDestination) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title?.nilIfEmpty ?? localized(item.messageCount == nil ? "Contribution" : "Conversation"))
                    .font(.headline)
                if let count = item.messageCount {
                    Text(localized("Messages: {0}", count)).foregroundStyle(.secondary)
                } else if let excerpt = item.excerpt, !excerpt.isEmpty {
                    Text(verbatim: excerpt).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            Text(localized("From {0}", outlet.context.name))
        }
    }

    @ViewBuilder private func destinationChoices(_ outlet: PersonalCustodyDestination) -> some View {
        if !loading {
            Section {
                ForEach(destinations, id: \.context.accountID) { destination in
                    Button {
                        abandonSignIn()
                        choose(destination, from: outlet)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(destination.context.name)
                            Text(verbatim: destination.context.origin.absoluteString)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(operation != nil)
                    .accessibilityIdentifier("custody-saved-destination-\(destination.context.accountID)")
                }
                if !showsSignIn {
                    Button(localized("Sign in to another Account")) {
                        showsSignIn = true
                        failure = nil
                    }
                    .accessibilityIdentifier("custody-destination-sign-in")
                    .disabled(operation != nil)
                }
            }
            if showsSignIn { signInFields }
        }
    }

    @ViewBuilder private var signInFields: some View {
        Section {
            if let attempt = signInAttempt {
                Text(localized("Open the sign-in link on this device or paste it here."))
                SecureField(localized("Paste the email link"), text: $link)
                    .textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("custody-email-link")
                Button(localized("Continue")) { completeSignIn(attempt) }
                    .disabled(link.isEmpty || operation != nil)
                    .accessibilityIdentifier("custody-complete-sign-in")
            } else {
                TextField(localized("Account address"), text: $address)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("custody-destination-address")
                TextField(localized("Email address"), text: $email)
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("custody-destination-email")
                Button(localized("Send sign-in link"), action: sendSignIn)
                    .disabled(address.isEmpty || email.isEmpty || operation != nil)
                    .accessibilityIdentifier("custody-send-sign-in")
            }
            Button(localized("Cancel"), role: .cancel) { abandonSignIn() }
                .disabled(operation != nil)
        }
    }

    private func reviewedSection(_ journey: PersonalCustodyJourney) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(localized("To {0}", journey.destination.context.name))
                Text(verbatim: journey.destination.context.origin.absoluteString)
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            switch copy {
            case let .receipt(.conversation(chat)):
                Text(localized("Copy saved"))
                Button(localized("Open conversation")) {
                    perform {
                        openingConversation = true
                        defer { openingConversation = false }
                        try await state.openPersonalCustodyConversation(chat.chatID, review: journey)
                        dismiss()
                    }
                }
                .disabled(operation != nil)
                .accessibilityIdentifier("custody-open-conversation")
            case let .receipt(.contribution(archive)):
                Text(localized("Copy saved"))
                Text(localized("Attachments copied: {0}", archive.attachments.count)).foregroundStyle(.secondary)
                SavedCustodyContribution(archive: archive, destination: journey.destination,
                                         fence: opening.fence, reviewCheck: journey.requireCurrent)
            case let .unconfirmed(id):
                Button(localized("Check for the copy")) { perform { copy = .receipt(try await journey.inspect(id)) } }
                    .disabled(operation != nil)
            case nil:
                Text(localized(item?.messageCount != nil
                    ? "The server can read this imported history."
                    : "Attachments are copied when the outlet can verify your upload for this contribution."))
                    .foregroundStyle(.secondary)
                Button(localized("Keep copy")) { perform { copy = .receipt(try await journey.confirm()) } }
                    .disabled(operation != nil)
                    .accessibilityIdentifier("confirm-personal-copy")
                Button(localized("Choose another Account")) {
                    reviewed = nil
                    failure = nil
                }
                .disabled(operation != nil)
            }
        }
    }

    private func load() async {
        loading = true
        failure = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let selected = try await state.personalCustodyOutlet()
            let source = try await opening.selection.item(state: state, outlet: selected)
            guard current, !Task.isCancelled else { return }
            outlet = selected
            item = source
            loading = false
            try await state.savedPersonalCustodyDestinations(outlet: selected) { destination in
                if current { remember(destination) }
            }
        } catch is CancellationError {
        } catch {
            if current { failure = localized("The selected source could not be opened.") }
        }
    }

    private func remember(_ destination: PersonalCustodyDestination) {
        destinations.removeAll { $0.context.accountID == destination.context.accountID }
        destinations.append(destination)
    }

    private func choose(_ destination: PersonalCustodyDestination, from outlet: PersonalCustodyDestination) {
        perform {
            let source = try await opening.selection.item(state: state, outlet: outlet)
            try await destination.requireCurrent()
            guard current, !Task.isCancelled else { throw CancellationError() }
            item = source
            reviewed = try PersonalCustodyJourney(outlet: outlet, destination: destination, item: source)
            copy = nil
        }
    }

    private func sendSignIn() {
        perform(signIn: true) {
            let id = UUID()
            try await state.beginCustodyDestinationSignIn(address: address, email: email, id: id)
            guard current, !Task.isCancelled else {
                state.cancelCustodyDestinationSignIn(id)
                throw CancellationError()
            }
            signInAttempt = id
        }
    }

    private func completeSignIn(_ attempt: UUID, entry: RecoveryEntry? = nil) {
        guard let outlet else { return }
        perform(signIn: true) {
            let destination: PersonalCustodyDestination
            let pasted = link
            link = ""
            if let entry { destination = try await state.completeCustodyDestinationSignIn(entry, id: attempt) }
            else { destination = try await state.completeCustodyDestinationSignIn(link: pasted, id: attempt) }
            let source = try await opening.selection.item(state: state, outlet: outlet)
            try await destination.requireCurrent()
            guard current, !Task.isCancelled else { throw CancellationError() }
            remember(destination)
            abandonSignIn()
            item = source
            reviewed = try PersonalCustodyJourney(outlet: outlet, destination: destination, item: source)
            copy = nil
        }
    }

    private func perform(signIn: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard current, operation == nil else { return }
        failure = nil
        operation = Task {
            defer { operation = nil }
            do { try await action() }
            catch is CancellationError {
                if current, !Task.isCancelled {
                    reviewed = nil
                    copy = nil
                    if signIn { resetSignInAttempt() }
                    failure = localized(signIn ? "Couldn’t sign in to that personal Account. Try again."
                                               : "The personal copy could not be confirmed.")
                }
            }
            catch PersonalCustodyHandoffError.unconfirmed(let id) {
                if current { copy = .unconfirmed(id) }
            }
            catch {
                guard current, !Task.isCancelled else { return }
                if case .unconfirmed = copy, (error as? BasstokAPIError)?.status == 404 {
                    failure = localized("No copy was found. Review before trying again.")
                } else if case .unconfirmed = copy {
                    failure = localized("The personal copy could not be confirmed.")
                    return
                } else if (error as? PersonalCustodyHandoffError) == .revisionChanged ||
                    (error as? BasstokAPIError)?.status == 409 {
                    failure = localized("The selected source changed. Open it again to review.")
                } else {
                    failure = localized(signIn ? "Couldn’t sign in to that personal Account. Try again."
                                               : "The personal copy could not be confirmed.")
                }
                reviewed = nil
                copy = nil
                if signIn { resetSignInAttempt() }
            }
        }
    }

    private func resetSignInAttempt() {
        if let signInAttempt { state.cancelCustodyDestinationSignIn(signInAttempt) }
        signInAttempt = nil
        link = ""
    }

    private func abandonSignIn() {
        resetSignInAttempt()
        showsSignIn = false
        address = ""
        email = ""
    }

    private func close() {
        operation?.cancel()
        abandonSignIn()
        outlet = nil
        item = nil
        destinations = []
        reviewed = nil
        copy = nil
    }
}

struct SavedCustodyContributions: View {
    @Environment(AppState.self) private var state
    @State private var fence: AppState.PresentationPublicationFence
    @State private var destination: PersonalCustodyDestination?
    @State private var page: AuthoredContributionArchivePage?
    @State private var cursor: String?
    @State private var request = UUID()
    @State private var failed = false
    @State private var titles: [String: String] = [:]

    init(fence: AppState.PresentationPublicationFence) {
        _fence = State(initialValue: fence)
    }

    private var current: Bool {
        state.canUsePersonalCustody && state.canPublishPresentation(fence) && !state.isCommunityContext
    }

    var body: some View {
        List {
            if current {
                if failed {
                    Text(localized("Saved contributions are unavailable."))
                    Button(localized("Try again")) { load(nil) }
                } else if let destination, let page {
                    if page.items.isEmpty { Text(localized("No saved contributions")) }
                    ForEach(page.items, id: \.self) { id in
                        NavigationLink {
                            SavedCustodyContributionDetail(archiveID: id, destination: destination, fence: fence)
                        } label: {
                            Text(titles[id] ?? localized("Saved contribution"))
                        }
                        .accessibilityIdentifier("saved-contribution-\(id)")
                    }
                    if let next = page.nextAfter { Button(localized("Next")) { load(next) } }
                    if cursor != nil { Button(localized("First page")) { load(nil) } }
                } else { ProgressView() }
            }
        }
        .navigationTitle(localized("Saved contributions"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("saved-contributions")
        .task(id: request) {
            guard current else { return }
            let selected = request
            do {
                let account = try await state.personalCustodyOutlet()
                let result = try await account.api.authoredContributionArchives(owner: account.context, after: cursor)
                try await account.requireCurrent()
                guard current, selected == request, !Task.isCancelled else { return }
                destination = account
                page = result
                for id in result.items {
                    guard current, selected == request, !Task.isCancelled else { return }
                    await readTitle(id, account: account, selected: selected)
                }
            } catch is CancellationError {
            } catch {
                if current, selected == request { failed = true }
            }
        }
        .onChange(of: current) { _, allowed in
            if !allowed { page = nil; destination = nil; titles = [:] }
        }
    }

    private func load(_ next: String?) {
        cursor = next
        page = nil
        titles = [:]
        failed = false
        request = UUID()
    }

    private func readTitle(_ id: String, account: PersonalCustodyDestination, selected: UUID) async {
        do {
            try await account.requireCurrent()
            let archive = try await account.api.readAuthoredContribution(id, owner: account.context)
            try await account.requireCurrent()
            guard current, selected == request, !Task.isCancelled else { return }
            titles[id] = archive.title?.nilIfEmpty ?? String(archive.body.prefix(80)).nilIfEmpty
        } catch { }
    }
}

private struct SavedCustodyContributionDetail: View {
    @Environment(AppState.self) private var state
    let archiveID: String
    let destination: PersonalCustodyDestination
    let fence: AppState.PresentationPublicationFence
    @State private var archive: AuthoredContributionArchive?
    @State private var request = UUID()
    @State private var failed = false

    private var current: Bool { state.canUsePersonalCustody && state.canPublishPresentation(fence) }

    var body: some View {
        List {
            if current {
                if let archive {
                    SavedCustodyContribution(archive: archive, destination: destination, fence: fence)
                } else if failed {
                    Text(localized("Saved contributions are unavailable."))
                    Button(localized("Try again")) { failed = false; request = UUID() }
                } else { ProgressView() }
            }
        }
        .navigationTitle(localized("Saved contribution"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            guard current else { return }
            do {
                try await destination.requireCurrent()
                let value = try await destination.api.readAuthoredContribution(archiveID, owner: destination.context)
                try await destination.requireCurrent()
                guard current, !Task.isCancelled else { return }
                archive = value
            } catch is CancellationError {
            } catch {
                if current { failed = true }
            }
        }
        .onChange(of: current) { _, allowed in if !allowed { archive = nil } }
    }
}

private struct SavedCustodyContribution: View {
    @Environment(AppState.self) private var state
    let archive: AuthoredContributionArchive
    let destination: PersonalCustodyDestination
    let fence: AppState.PresentationPublicationFence
    var reviewCheck: @Sendable () async throws -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = archive.title?.nilIfEmpty { Text(verbatim: title).font(.headline) }
            if let coverLine = archive.coverLine?.nilIfEmpty { Text(verbatim: coverLine) }
            Text(verbatim: archive.body).textSelection(.enabled)
        }
        ForEach(archive.attachments, id: \.id) { attachment in
            CustodyAttachmentButton(name: attachment.name, mediaType: attachment.mediaType,
                                    identifier: attachment.id, isCurrent: {
                state.canUsePersonalCustody && state.canPublishPresentation(fence)
            }, prepare: {
                try await PersonalCustodyAttachmentFile.prepare(attachment, from: archive,
                                                                 in: destination, reviewCheck: reviewCheck)
            })
        }
    }
}

struct CustodyAttachmentButton: View {
    let name: String
    let mediaType: String
    let identifier: String
    let isCurrent: () -> Bool
    let prepare: @MainActor () async throws -> PersonalCustodyAttachmentFile
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { SwiftUI.Label(name, systemImage: "doc") }
        .disabled(!isCurrent())
        .accessibilityIdentifier("custody-attachment-\(identifier)")
        .sheet(isPresented: $showing) {
            CustodyDocumentPreview(name: name, mediaType: mediaType, isCurrent: isCurrent, prepare: prepare)
        }
        .onChange(of: isCurrent()) { _, allowed in if !allowed { showing = false } }
    }
}

private struct CustodyDocumentPreview: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let mediaType: String
    let isCurrent: () -> Bool
    let prepare: @MainActor () async throws -> PersonalCustodyAttachmentFile
    @State private var file: PersonalCustodyAttachmentFile?
    @State private var request = UUID()
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let file, isCurrent() {
                    if mediaType == "application/pdf" { NativePDFPreview(url: file.url) }
                    else if QLPreviewController.canPreview(file.url as NSURL) {
                        NativeDocumentPreview(url: file.url)
                    } else {
                        ContentUnavailableView {
                            SwiftUI.Label(name, systemImage: "doc")
                        }
                    }
                } else if failed {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("Attachment unavailable"), systemImage: "doc")
                    } actions: {
                        Button(localized("Try again")) { failed = false; request = UUID() }
                    }
                } else { ProgressView() }
            }
            .accessibilityIdentifier("custody-attachment-preview")
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(localized("Close")) { dismiss() } }
                // Match Safari's native Share and Save to Files. Cancel and Save
                // return to the same preview and the selected source stays open.
                if let file, isCurrent() {
                    ToolbarItem(placement: .topBarTrailing) {
                        CustodyFileShareButton(file: file.url, isCurrent: isCurrent)
                            .frame(width: 44, height: 44)
                    }
                }
            }
        }
        .task(id: request) {
            guard isCurrent() else { return }
            do {
                let selected = try await prepare()
                guard !Task.isCancelled, isCurrent() else { selected.remove(); return }
                file = selected
            } catch is CancellationError {
            } catch {
                if isCurrent(), !Task.isCancelled { failed = true }
            }
        }
        .onChange(of: isCurrent()) { _, allowed in
            if !allowed { remove(); dismiss() }
        }
        .onDisappear { remove() }
    }

    private func remove() {
        file?.remove()
        file = nil
    }
}

// UIKit presents the same activity controller as the original. It anchors
// regular-width presentation to the real Share button and keeps the preview
// mounted when the system picker is cancelled or finishes.
private struct CustodyFileShareButton: UIViewControllerRepresentable {
    let file: URL
    let isCurrent: () -> Bool

    func makeUIViewController(context: Context) -> Controller { Controller(file: file, isCurrent: isCurrent) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.isCurrent = isCurrent
        controller.view.isUserInteractionEnabled = isCurrent()
        if !isCurrent() { controller.dismissShare() }
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.dismissShare()
    }

    @MainActor final class Controller: UIViewController {
        let file: URL
        var isCurrent: () -> Bool
        private weak var activity: UIActivityViewController?

        init(file: URL, isCurrent: @escaping () -> Bool) {
            self.file = file
            self.isCurrent = isCurrent
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
            button.accessibilityLabel = localized("Share")
            button.accessibilityIdentifier = "custody-attachment-share"
            button.addAction(UIAction { [weak self] _ in self?.share() }, for: .touchUpInside)
            view = button
            preferredContentSize = CGSize(width: 44, height: 44)
        }

        private func share() {
            guard isCurrent(), activity == nil, presentedViewController == nil, view.window != nil else { return }
            let controller = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            controller.popoverPresentationController?.sourceView = view
            controller.popoverPresentationController?.sourceRect = view.bounds
            activity = controller
            present(controller, animated: true)
        }

        func dismissShare() {
            activity?.dismiss(animated: false)
            activity = nil
        }
    }
}
