import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct PrivateChatImportRequest: Identifiable, Sendable {
    let id = UUID()
    let owner: MemberIdentity
    let fence: AppState.PresentationPublicationFence
    let file: URL?

    @MainActor init?(state: AppState, file: URL? = nil) {
        guard state.canImportPrivateChatHistory, let owner = state.currentMemberIdentity else { return nil }
        self.owner = owner; fence = state.presentationPublicationFence(); self.file = file
    }
    @MainActor func isCurrent(in state: AppState) -> Bool {
        state.canImportPrivateChatHistory && state.currentMemberIdentity == owner && state.canPublishPresentation(fence)
    }
}

@MainActor @Observable
final class PrivateChatImportPresentation {
    enum Phase {
        case choosing, reading, options
        case preview(WhatsAppPreparedSource), needsPreview(WhatsAppPreparedSource), uploading(WhatsAppPreparedSource)
        case unreadable(String), unconfirmed(WhatsAppPreparedSource)

        var source: WhatsAppPreparedSource? {
            switch self { case let .preview(value), let .needsPreview(value), let .uploading(value), let .unconfirmed(value): value; default: nil }
        }
        var busy: Bool {
            switch self { case .reading, .uploading: true; default: false }
        }
    }
    private(set) var phase = Phase.choosing
    private(set) var selection: WhatsAppImportSelection?
    var transcript = "" {
        didSet { if transcript != oldValue { invalidatePreview() } }
    }
    var dialect = WhatsAppTranscriptDialect.bracketedNumeric {
        didSet { if dialect != oldValue { invalidatePreview() } }
    }
    var showsOptions = false
    private let worker = WhatsAppImportSourceWorker()
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private let workspaceParent: URL

    init(workspaceParent: URL = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()) {
        self.workspaceParent = workspaceParent
    }
    private func current(_ ticket: UUID, request: PrivateChatImportRequest, state: AppState) -> Bool {
        ticket == generation && !Task.isCancelled && request.isCurrent(in: state)
    }
    func select(_ file: URL, request: PrivateChatImportRequest, state: AppState) {
        cancel()
        let ticket = generation
        phase = .reading
        task = Task {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            do {
                let selected = try await worker.stage(url: file, workspaceParent: workspaceParent)
                guard current(ticket, request: request, state: state) else { try? await worker.discard(selected); return }
                selection = selected; transcript = selected.uniqueTranscript ?? ""
                showsOptions = selected.uniqueTranscript == nil
                phase = .options
                if !transcript.isEmpty { preview(request: request, state: state) }
            } catch {
                guard current(ticket, request: request, state: state) else { return }
                phase = .unreadable("This export couldn’t be read. Choose a WhatsApp ZIP export containing its chat text and any supplied media.")
            }
        }
    }
    func preview(request: PrivateChatImportRequest, state: AppState) {
        guard let selection, !transcript.isEmpty, !phase.busy, request.isCurrent(in: state) else { return }
        let previous = phase.source
        task?.cancel(); generation = UUID()
        let ticket = generation, transcript = transcript, dialect = dialect
        phase = .reading
        task = Task {
            do {
                if let previous { try await worker.discardPrepared(previous) }
                let prepared = try await worker.prepare(selection, transcript: transcript, dialect: dialect, owner: request.owner)
                guard current(ticket, request: request, state: state) else { try? await worker.discardPrepared(prepared); return }
                phase = .preview(prepared)
            } catch {
                guard current(ticket, request: request, state: state) else { return }
                showsOptions = true
                if (error as? WhatsAppSourceError)?.code == "no_supported_transcript_boundaries" {
                    phase = .unreadable("Choose the message layout that matches your chat text, then preview again.")
                } else {
                    phase = .unreadable("This chat couldn’t be prepared. Check the chat text file and layout, or choose another export.")
                }
            }
        }
    }
    func invalidatePreview() {
        guard !phase.busy else { return }
        if let previous = phase.source {
            phase = .needsPreview(previous)
        } else { phase = .options }
    }
    func submit(request: PrivateChatImportRequest, state: AppState, completed: @escaping @MainActor @Sendable (Chat) -> Void) {
        guard case let .preview(source) = phase, let selection, request.isCurrent(in: state) else { return }
        task?.cancel(); generation = UUID()
        let ticket = generation
        phase = .uploading(source)
        task = Task {
            do {
                let chat = try await state.importPrivateChatHistory(source, workspaceParent: selection.workspace, admittedUnder: request.fence)
                guard current(ticket, request: request, state: state) else { return }
                completed(chat)
            } catch {
                guard current(ticket, request: request, state: state) else { return }
                phase = .unconfirmed(source)
            }
        }
    }
    func cancel() {
        generation = UUID(); task?.cancel(); task = nil
        if let selection { Task { try? await worker.discard(selection) } }
        selection = nil; phase = .choosing
    }
}


struct PrivateChatImportView: View {
    let request: PrivateChatImportRequest
    let completed: @MainActor @Sendable (Chat) -> Void
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var model = PrivateChatImportPresentation()
    @State private var showsFiles = false
    @FocusState private var editingFilename: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(model.selection == nil ? "Choose export" : "Choose another export", systemImage: "doc.zipper") { choose() }
                        .disabled(model.phase.busy).accessibilityIdentifier("private-chat-import-file")
                    if let selection = model.selection {
                        Text(verbatim: selection.displayName).font(.footnote).foregroundStyle(.secondary)
                        if selection.textFileCount == 0 {
                            Text("No chat text file was found. Choose an export containing the chat text, or enter its exact filename under Export options.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("WhatsApp export")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Keep a private, read-only copy of one WhatsApp chat in Basstok.")
                        Text("Export the chat from WhatsApp, with media if wanted, then choose its ZIP file here. Your WhatsApp chat stays unchanged.")
                    }
                }
                if model.selection != nil {
                    Section {
                        DisclosureGroup("Export options", isExpanded: $model.showsOptions) {
                            if let selection = model.selection, !selection.textFiles.isEmpty {
                                Picker("Chat text file", selection: $model.transcript) {
                                    if !selection.textFiles.contains(model.transcript) { Text("Other text file").tag(model.transcript) }
                                    ForEach(selection.textFiles, id: \.self) { Text(verbatim: $0).tag($0) }
                                }.accessibilityIdentifier("private-chat-import-transcript")
                                if selection.textFileCount > UInt64(selection.textFiles.count) {
                                    Text("If your chat text isn’t listed, enter its exact filename below.").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            LabeledContent("Filename") {
                                TextField("Required", text: $model.transcript)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .focused($editingFilename)
                                    .onSubmit { editingFilename = false; model.preview(request: request, state: state) }
                                    .accessibilityLabel("Chat text file")
                                    .accessibilityIdentifier("private-chat-import-filename")
                            }
                            Picker("Message layout", selection: $model.dialect) {
                                Text("[Date, time] Name: message").tag(WhatsAppTranscriptDialect.bracketedNumeric)
                                Text("Date, time - Name: message").tag(WhatsAppTranscriptDialect.dashNumeric)
                            }.accessibilityIdentifier("private-chat-import-layout")
                            Text("Match the start of a line in the exported text. Dates stay as written; Basstok doesn’t guess their time zone or date order.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button("Preview chat") { model.preview(request: request, state: state) }
                                .disabled(model.transcript.isEmpty).accessibilityIdentifier("private-chat-import-preview")
                        }
                        .disabled(model.phase.busy)
                    }
                }
                switch model.phase {
                case .choosing, .options, .needsPreview: EmptyView()
                case .reading:
                    Section { HStack { ProgressView(); Text("Reading export…").foregroundStyle(.secondary) } }
                case let .preview(source): preview(source)
                case .uploading:
                    Section { HStack { ProgressView(); Text("Importing chat…").foregroundStyle(.secondary) } }
                case let .unreadable(message):
                    Section { Text(verbatim: message).foregroundStyle(.secondary).accessibilityIdentifier("private-chat-import-error") }
                case .unconfirmed:
                    Section {
                        Text("Import couldn’t be confirmed. Your export is unchanged. Check Messages before starting again.")
                            .foregroundStyle(.secondary).accessibilityIdentifier("private-chat-import-unconfirmed")
                        Button("Check Messages") { dismiss() }
                    }
                }
            }
            .navigationTitle("Import chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(closeTitle) { dismiss() }.accessibilityIdentifier("private-chat-import-close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { model.submit(request: request, state: state, completed: completed) }
                        .disabled(!canImport).accessibilityIdentifier("private-chat-import-confirm")
                }
            }
            .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
                if case let .success(files) = result, let file = files.first { model.select(file, request: request, state: state) }
            }
            .task {
                if let file = request.file { model.select(file, request: request, state: state) }
            }
            .onDisappear { model.cancel() }
        }
    }
    private var canImport: Bool {
        if case .preview = model.phase { return request.isCurrent(in: state) }
        return false
    }
    private var closeTitle: String {
        if case .uploading = model.phase { return "Close" }
        return "Cancel"
    }
    private func choose() {
        showsFiles = true
    }
    @ViewBuilder private func preview(_ source: WhatsAppPreparedSource) -> some View {
        Section {
            LabeledContent("Messages", value: source.preview.messages.formatted())
            LabeledContent("Supplied files", value: source.preview.files.formatted())
        } header: {
            Text("Summary")
                .accessibilityIdentifier("private-chat-import-summary-heading")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Only you can read this copy in Basstok. Exported names are not Basstok accounts, and replies require a separate live chat.")
                if source.preview.warnings > 0 {
                    Text("Source notes, unresolved dates and unavailable media references are kept with the copy.")
                }
                Text("Nothing is uploaded until you tap Import.")
                    .accessibilityIdentifier("private-chat-import-local-preview")
            }
        }
        if !source.preview.samples.isEmpty {
            Section {
                ForEach(Array(source.preview.samples.enumerated()), id: \.offset) { _, sample in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: sample.claimedLabel ?? (sample.attribution == "system" ? "Notice" : "Imported message"))
                            .font(.subheadline.weight(.semibold))
                        if let time = sample.literalTime { Text(verbatim: time).font(.caption).foregroundStyle(.secondary) }
                        Text(verbatim: sample.text).font(.body).lineLimit(5)
                    }.padding(.vertical, 4)
                }
            } header: {
                Text("Preview").accessibilityIdentifier("private-chat-import-preview-heading")
            }
        }
    }
}
