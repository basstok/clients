import AVFoundation
import CoreTransferable
import CryptoKit
import ImageIO
import Observation
import PhotosUI
import SwiftUI
import TOCropViewController
import UIKit
import UniformTypeIdentifiers


enum PhotoEditingPurpose: Equatable, Sendable {
    case attachment, avatar

    var maximumPixels: Int { self == .avatar ? 1024 : 4096 }
    var maximumBytes: Int { self == .avatar ? 4 * 1024 * 1024 : 8 * 1024 * 1024 }
}

enum EditedPhoto {
    static let maximumInputBytes = 8 * 1024 * 1024

    static func decode(_ data: Data, purpose: PhotoEditingPurpose) throws -> UIImage {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0,
              width.doubleValue * height.doubleValue <= 100_000_000,
              let image = attachmentThumbnail(data, maximumPixelSize: PhotoEditingPurpose.attachment.maximumPixels)
        else { throw BasstokTransportError.payloadTooLarge }
        return UIImage(cgImage: image)
    }

    static func encode(_ image: UIImage, purpose: PhotoEditingPurpose) throws -> Data {
        guard purpose != .avatar || abs(image.size.width - image.size.height) <= 1 else { throw BasstokTransportError.mediaCaptureFailed }
        let normalized = try prepare(image, purpose: purpose)
        guard let data = normalized.jpegData(compressionQuality: 0.9), !data.isEmpty,
              data.count <= purpose.maximumBytes else { throw BasstokTransportError.payloadTooLarge }
        return data
    }

    static func prepare(_ image: UIImage, purpose: PhotoEditingPurpose) throws -> UIImage {
        let width = image.size.width * image.scale, height = image.size.height * image.scale
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              width * height <= 100_000_000
        else { throw BasstokTransportError.mediaCaptureFailed }
        let scale = min(1, CGFloat(purpose.maximumPixels) / max(width, height))
        let size = CGSize(width: max(1, floor(width * scale)), height: max(1, floor(height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true; format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

final class MediaEditingFile: Sendable {
    let url: URL

    init(data: Data, type: UTType) throws {
        guard !data.isEmpty, data.count <= 64 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("basstok-media-edit-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "mp4")")
        do {
            try data.write(to: url, options: .completeFileProtection)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    init(copying source: URL, maximumBytes: Int = 64 * 1024 * 1024) throws {
        guard source.isFileURL else { throw BasstokTransportError.mediaCaptureFailed }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard source.isFileURL, values.isRegularFile == true,
              let size = values.fileSize, size > 0, size <= maximumBytes
        else { throw BasstokTransportError.payloadTooLarge }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("basstok-media-edit-\(UUID().uuidString).\(source.pathExtension)")
        do {
            try FileManager.default.copyItem(at: source, to: url)
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { throw BasstokTransportError.payloadTooLarge }
            try FileManager.default.setAttributes([.posixPermissions: 0o600,
                .protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func exportedCopy() throws -> URL {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("basstok-edited-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try FileManager.default.copyItem(at: url, to: output)
            try FileManager.default.setAttributes([.posixPermissions: 0o600,
                .protectionKey: FileProtectionType.complete], ofItemAtPath: output.path)
            return output
        } catch { try? FileManager.default.removeItem(at: output); throw error }
    }

    static func read(_ asset: Asset, api: BasstokAPI, isCurrent: @escaping @MainActor () -> Bool) async throws -> MediaEditingFile {
        guard asset.size > 0, asset.size <= 64 * 1024 * 1024 else { throw BasstokTransportError.payloadTooLarge }
        var offset: UInt64 = 0
        var file: MediaEditingFile?
        var handle: FileHandle?
        defer { try? handle?.close() }
        var digest = SHA256()
        while offset < asset.size {
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            let length = Int(min(asset.size - offset, 4 * 1024 * 1024))
            let data = try await api.assetRange(id: asset.id, offset: offset, length: length)
            guard data.count == length else { throw BasstokTransportError.invalidResponse }
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            if let handle { try handle.write(contentsOf: data) }
            else {
                let owned = try MediaEditingFile(data: data, type: UTType(mimeType: asset.mediaType) ?? .mpeg4Movie)
                file = owned
                handle = try FileHandle(forWritingTo: owned.url)
                _ = try handle?.seekToEnd()
            }
            digest.update(data: data)
            offset += UInt64(data.count)
        }
        guard let file, digest.finalize().map({ String(format: "%02x", $0) }).joined() == asset.sha256 else {
            throw BasstokTransportError.invalidResponse
        }
        return file
    }
}

private struct ImportedEditingMovie: Transferable {
    let file: MediaEditingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            ImportedEditingMovie(file: try MediaEditingFile(copying: received.file))
        }
    }
}

enum EditedMedia {
    case photo(Data)
    case video(MediaEditingFile)
}

private enum MediaEditingFailure: Error, Equatable {
    case videoEditorUnavailable
}

enum MediaEditingContent {
    case photo(UIImage, PhotoEditingPurpose)
    case video(MediaEditingFile, TimeInterval)
}

struct MediaEditingRequest: Identifiable {
    enum Original: Equatable {
        case attachment(UploadAttachment)
        case asset(Asset)
    }
    enum Intent {
        case selection
        case requiredEdit // Avatar-purpose acquisition.
        case edit(Original)
    }
    let id = UUID()
    let content: MediaEditingContent
    var intent: Intent = .requiredEdit
    var isCurrent: @MainActor () -> Bool = { true }

    var showsEditor: Bool {
        if case .selection = intent { return false }
        return true
    }

    var original: Original? {
        if case .edit(let attachment) = intent { return attachment }
        return nil
    }
}

struct MediaEditAttempt {
    let fence: AppState.PresentationPublicationFence
    private(set) var closed = false

    mutating func claim(current: AppState.PresentationPublicationFence, hasAccess: Bool) -> Bool {
        guard !closed, fence == current, hasAccess else { return false }
        closed = true
        return true
    }

    mutating func cancel() { closed = true }
}

@MainActor @Observable
final class MediaLibraryEditing {
    var presented = false
    var selection: PhotosPickerItem?
    var request: MediaEditingRequest?
    private(set) var attempt: MediaEditAttempt?
    private(set) var operation: Task<Void, Never>?
    private var generation = UUID()
    private var selectionIsCurrent: @MainActor () -> Bool = { true }
    private var selectionReceiver: (@MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void)?

    func choose(state: AppState, purpose: PhotoEditingPurpose = .attachment,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        receive: (@MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void)? = nil) {
        guard isCurrent() else { return }
        cancel()
        selectionIsCurrent = isCurrent
        selectionReceiver = receive
        attempt = MediaEditAttempt(fence: state.presentationPublicationFence())
        presented = true
    }

    func selectFile(_ url: URL, state: AppState,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        receive: (@MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void)? = nil) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension)
        guard let type, type.conforms(to: .image) || type.conforms(to: .movie) else { return false }
        guard isCurrent() else { return true }
        cancel()
        selectionIsCurrent = isCurrent
        selectionReceiver = receive
        attempt = MediaEditAttempt(fence: state.presentationPublicationFence())
        do {
            if type.conforms(to: .movie) {
                let file = try MediaEditingFile(copying: url)
                request = MediaEditingRequest(content: .video(file, 10 * 60), intent: .selection, isCurrent: isCurrent)
            } else {
                let file = try MediaEditingFile(copying: url, maximumBytes: EditedPhoto.maximumInputBytes)
                let data = try Data(contentsOf: file.url, options: .mappedIfSafe)
                request = MediaEditingRequest(content: .photo(try EditedPhoto.decode(data, purpose: .attachment), .attachment),
                    intent: .selection, isCurrent: isCurrent)
            }
        } catch { report(error, state: state) }
        return true
    }

    func edit(_ attachment: UploadAttachment, state: AppState, isCurrent: @escaping @MainActor () -> Bool = { true }) {
        guard isCurrent(), attachment.mediaType.hasPrefix("image/") || attachment.mediaType.hasPrefix("video/") else { return }
        cancel()
        attempt = MediaEditAttempt(fence: state.presentationPublicationFence())
        do {
            request = MediaEditingRequest(content: try editingContent(attachment), intent: .edit(.attachment(attachment)), isCurrent: isCurrent)
        } catch { cancel(); report(error, state: state) }
    }

    // Mail draft autosave already owns these immutable Assets. Explicit Edit
    // borrows their existing authorized read, then returns to that same draft.
    func edit(_ asset: Asset, state: AppState, isCurrent: @escaping @MainActor () -> Bool) {
        guard isCurrent(), asset.mediaType.hasPrefix("image/") || asset.mediaType.hasPrefix("video/") else { return }
        cancel()
        let fence = state.presentationPublicationFence()
        attempt = MediaEditAttempt(fence: fence)
        let currentGeneration = generation
        operation = Task {
            defer { if generation == currentGeneration { operation = nil } }
            do {
                guard isCurrent(), state.canPublishPresentation(fence) else { return }
                let maximumBytes = asset.mediaType.hasPrefix("image/") ? EditedPhoto.maximumInputBytes : 64 * 1024 * 1024
                guard asset.size > 0, asset.size <= UInt64(maximumBytes) else { throw BasstokTransportError.payloadTooLarge }
                let file = try await state.mediaEditingFile(for: asset, admittedUnder: fence) { [weak self, weak state] in
                    guard let self, let state else { return false }
                    return self.generation == currentGeneration && state.canPublishPresentation(fence) && isCurrent()
                }
                guard !Task.isCancelled, generation == currentGeneration, state.canPublishPresentation(fence), isCurrent() else { return }
                let original = UploadAttachment(id: asset.id, name: asset.name, mediaType: asset.mediaType, fileURL: file.url)
                request = MediaEditingRequest(content: try editingContent(original), intent: .edit(.asset(asset)), isCurrent: isCurrent)
            } catch is CancellationError {} catch {
                if generation == currentGeneration, state.canPublishPresentation(fence), isCurrent() { report(error, state: state) }
            }
        }
    }

    private func editingContent(_ attachment: UploadAttachment) throws -> MediaEditingContent {
        if attachment.mediaType.hasPrefix("video/") {
            let file: MediaEditingFile
            if let url = attachment.fileURL { file = try MediaEditingFile(copying: url) }
            else if let data = attachment.data {
                file = try MediaEditingFile(data: data, type: UTType(mimeType: attachment.mediaType) ?? .mpeg4Movie)
            } else { throw BasstokTransportError.mediaCaptureFailed }
            guard UIVideoEditorController.canEditVideo(atPath: file.url.path) else { throw MediaEditingFailure.videoEditorUnavailable }
            return .video(file, 10 * 60)
        }
        let data: Data
        if let bytes = attachment.data { data = bytes }
        else if let url = attachment.fileURL {
            let file = try MediaEditingFile(copying: url, maximumBytes: EditedPhoto.maximumInputBytes)
            data = try Data(contentsOf: file.url, options: .mappedIfSafe)
        } else { throw BasstokTransportError.mediaCaptureFailed }
        return .photo(try EditedPhoto.decode(data, purpose: .attachment), .attachment)
    }

    func acceptSelection(requestID: UUID, state: AppState,
        receive: @escaping @MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void) {
        guard let request, request.id == requestID, !request.showsEditor else { return }
        let result: Result<EditedMedia?, Error> = Result {
            switch request.content {
            case .photo(let image, let purpose): return .photo(try EditedPhoto.encode(image, purpose: purpose))
            case .video(let file, _): return .video(file)
            }
        }
        finish(result, requestID: requestID, state: state, receive: selectionReceiver ?? receive)
    }

    func cancel() {
        generation = UUID(); operation?.cancel(); operation = nil
        attempt?.cancel(); attempt = nil
        selection = nil; presented = false; request = nil
        selectionIsCurrent = { true }; selectionReceiver = nil
    }

    func load(_ item: PhotosPickerItem, purpose: PhotoEditingPurpose, state: AppState) {
        guard operation == nil, let attempt, state.canPublishPresentation(attempt.fence), selectionIsCurrent() else { return }
        let currentGeneration = generation
        operation = Task {
            defer { if generation == currentGeneration { operation = nil } }
            do {
                let content: MediaEditingContent
                if purpose != .avatar, item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let movie = try await item.loadTransferable(type: ImportedEditingMovie.self) else {
                        throw BasstokTransportError.mediaCaptureFailed
                    }
                    content = .video(movie.file, 10 * 60)
                } else {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw BasstokTransportError.mediaCaptureFailed }
                    content = .photo(try EditedPhoto.decode(data, purpose: purpose), purpose)
                }
                try Task.checkCancellation()
                guard generation == currentGeneration, state.canPublishPresentation(attempt.fence),
                      state.isAuthenticated, !state.accountPresentationUnavailable, selectionIsCurrent() else { return }
                request = MediaEditingRequest(content: content, intent: purpose == .avatar ? .requiredEdit : .selection,
                    isCurrent: selectionIsCurrent)
            } catch is CancellationError {} catch {
                if generation == currentGeneration, state.canPublishPresentation(attempt.fence) { report(error, state: state) }
            }
        }
    }

    func finish(_ result: Result<EditedMedia?, Error>, requestID: UUID, state: AppState,
        receive: @escaping @MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void) {
        guard let request, request.id == requestID, operation == nil else { return }
        guard request.isCurrent() else { cancel(); return }
        guard var attempt, attempt.claim(current: state.presentationPublicationFence(),
            hasAccess: state.isAuthenticated && !state.accountPresentationUnavailable) else { cancel(); return }
        self.attempt = attempt
        let currentGeneration = generation
        operation = Task {
            defer { if generation == currentGeneration { cancel() } }
            do {
                if let media = try result.get() {
                    try Task.checkCancellation()
                    guard generation == currentGeneration, request.isCurrent() else { return }
                    await receive(media, attempt.fence)
                }
            } catch is CancellationError {} catch {
                if state.canPublishPresentation(attempt.fence) { state.reportMediaFailure(error) }
            }
        }
    }

    private func report(_ error: Error, state: AppState) {
        if (error as? MediaEditingFailure) == .videoEditorUnavailable {
            state.notice = AppNotice(style: .information, title: localized("Video editor unavailable"),
                message: localized("This video can’t be edited on this device. You can still send the attachment."), retryable: false)
        } else { state.reportMediaFailure(error) }
    }
}

// The existing picker owns its request and lifetime. This value only routes its
// presentation from a small input/avatar to that screen's original workspace.
private struct MediaEditingPresentation: Equatable, Sendable {
    let editor: MediaLibraryEditing
    let requestID: UUID
    let finish: @MainActor (Result<EditedMedia?, Error>) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.editor === rhs.editor && lhs.requestID == rhs.requestID
    }
}

private struct MediaEditingPreference: PreferenceKey {
    static var defaultValue: [MediaEditingPresentation] { [] }
    static func reduce(value: inout [MediaEditingPresentation], nextValue: () -> [MediaEditingPresentation]) {
        for next in nextValue() where !value.contains(next) { value.append(next) }
    }
}


// Attach once to a complete screen, not its input bar or avatar. Keeping the
// original content mounted preserves editing buffers and onDisappear cleanup.
struct MediaEditingWorkspace: ViewModifier {
    @Environment(AppState.self) private var state
    @State private var offered: [MediaEditingPresentation] = []
    @State private var conflicting = false
    let normalNavigationBarVisibility: Visibility
    let normalTabBarVisibility: Visibility

    init(normalNavigationBarVisibility: Visibility = .visible,
         normalTabBarVisibility: Visibility = .automatic) {
        self.normalNavigationBarVisibility = normalNavigationBarVisibility
        self.normalTabBarVisibility = normalTabBarVisibility
    }

    private var presentation: MediaEditingPresentation? {
        guard offered.count == 1, let value = offered.first,
              value.editor.request?.id == value.requestID,
              let attempt = value.editor.attempt, state.canPublishPresentation(attempt.fence),
              state.isAuthenticated, !state.accountPresentationUnavailable else { return nil }
        return value
    }

    func body(content: Self.Content) -> some View {
        let presentation = self.presentation
        let replacing = presentation != nil || conflicting
        content
            .opacity(replacing ? 0 : 1)
            .allowsHitTesting(!replacing)
            .accessibilityHidden(replacing)
            .disabled(replacing)
            // The original screen owns sizing and keyboard safe-area layout.
            // The editor covers it without becoming a second sizing sibling.
            .overlay {
                if let presentation, let request = presentation.editor.request {
                    MediaEditingView(content: request.content, completion: presentation.finish)
                        .id(request.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background).ignoresSafeArea()
                        .disabled(presentation.editor.operation != nil)
                        .interactiveDismissDisabled()
                        .accessibilityIdentifier("media-editing-workspace")
                } else if conflicting {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("Couldn’t open the editor"), systemImage: "photo")
                    } description: {
                        Text(localized("Choose one item again."))
                    } actions: {
                        Button(localized("Done")) { conflicting = false }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
                }
            }
        // Restore on the surviving host; deleting a hidden editor child alone
        // can leave its original navigation controller's bars hidden.
        .toolbar(replacing ? .hidden : normalNavigationBarVisibility, for: .navigationBar)
        .toolbar(replacing ? .hidden : .automatic, for: .bottomBar)
        .toolbar(replacing ? .hidden : normalTabBarVisibility, for: .tabBar)
        .onPreferenceChange(MediaEditingPreference.self) { [offered = $offered] in offered.wrappedValue = $0 }
        .transformPreference(MediaEditingPreference.self) { $0 = [] }
        .onChange(of: offered.map(\.requestID)) {
            if offered.count > 1 {
                conflicting = true
                for value in offered { value.editor.cancel() }
            } else if offered.count == 1 { conflicting = false }
        }
        .onDisappear { offered = []; conflicting = false }
    }
}

struct MediaLibraryEditor: ViewModifier {
    @Environment(AppState.self) private var state
    @Bindable var editor: MediaLibraryEditing
    var purpose: PhotoEditingPurpose = .attachment
    let receive: @MainActor (EditedMedia, AppState.PresentationPublicationFence) async -> Void

    func body(content: Self.Content) -> some View {
        content
            .photosPicker(isPresented: $editor.presented, selection: $editor.selection,
                matching: purpose == .avatar ? .images : .any(of: [.images, .videos]))
            .preference(key: MediaEditingPreference.self, value: editor.request.flatMap { request in
                guard request.showsEditor else { return nil }
                let requestID = request.id
                return [MediaEditingPresentation(editor: editor, requestID: requestID) { result in
                    editor.finish(result, requestID: requestID, state: state, receive: receive)
                }]
            } ?? [])
            .task(id: editor.request?.id) {
                if let request = editor.request, !request.showsEditor {
                    editor.acceptSelection(requestID: request.id, state: state, receive: receive)
                }
            }
            .onChange(of: editor.selection) { _, item in
                if let item { editor.load(item, purpose: purpose, state: state) }
            }
            .onChange(of: state.personalPresentationScope) { editor.cancel() }
            .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { editor.cancel() } }
            .onChange(of: editor.request?.isCurrent() ?? true) { _, valid in
                // A queued observation can describe an earlier render. Only
                // invalidate the exact current request when it is still lost.
                if !valid, let request = editor.request, !request.isCurrent(), editor.request?.id == request.id {
                    editor.cancel()
                }
            }
            .onDisappear {
                editor.cancel()
            }
    }
}

struct AttachmentMediaEditor: ViewModifier {
    @Environment(AppState.self) private var state
    let editor: MediaLibraryEditing
    let scope: AttachmentStagingScope
    let receive: (UploadAttachment, MediaEditingRequest.Original?) -> Void

    func body(content: Self.Content) -> some View {
        let request = editor.request
        content.modifier(MediaLibraryEditor(editor: editor) { media, fence in
            guard request?.isCurrent() != false else { return }
            guard let attachment = await editedMediaAttachment(media, state: state, scope: scope, fence: fence) else { return }
            guard !Task.isCancelled, request?.isCurrent() != false, state.canStageAttachment(in: scope, admittedUnder: fence) else {
                await state.discardStagedAttachment(attachment, scope: scope,
                    quarantineConnection: fence.connection)
                return
            }
            receive(attachment, request?.original)
        })
        .onChange(of: scope) { editor.cancel() }
    }
}

@MainActor
func editedMediaAttachment(_ media: EditedMedia, state: AppState, scope: AttachmentStagingScope,
    fence: AppState.PresentationPublicationFence) async -> UploadAttachment? {
    guard !Task.isCancelled, state.canStageAttachment(in: scope, admittedUnder: fence) else { return nil }
    switch media {
    case .photo(let data):
        return UploadAttachment(id: StableIdentity.uuid(), name: "Photo.jpg", mediaType: "image/jpeg", data: data)
    case .video(let file):
        do {
            let compatible = try await capturedMP4Movie(from: file.url)
            defer { try? FileManager.default.removeItem(at: compatible) }
            let size = try compatible.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let duration = try await AVURLAsset(url: compatible).load(.duration)
            guard size > 0, size <= 64 * 1024 * 1024, duration.seconds.isFinite,
                  duration.seconds > 0, duration.seconds <= 10 * 60 + 1 else { throw BasstokTransportError.payloadTooLarge }
            guard !Task.isCancelled, state.canStageAttachment(in: scope, admittedUnder: fence),
                  let attachment = await state.prepareFileAttachment(compatible, scope: scope, name: "Video.mp4") else { return nil }
            guard !Task.isCancelled, state.canStageAttachment(in: scope, admittedUnder: fence) else {
                await state.discardStagedAttachment(attachment, scope: scope)
                return nil
            }
            return attachment
        } catch is CancellationError { return nil }
        catch { if state.canPublishPresentation(fence) { state.reportMediaFailure(error) }; return nil }
    }
}


struct MediaEditingView: View {
    let content: MediaEditingContent
    let completion: (Result<EditedMedia?, Error>) -> Void

    var body: some View {
        switch content {
        case .photo(let image, let purpose): PhotoCropEditor(image: image, purpose: purpose, completion: completion).ignoresSafeArea()
        case .video(let file, let maximumDuration): VideoTrimEditor(file: file, maximumDuration: maximumDuration, completion: completion).ignoresSafeArea()
        }
    }
}

struct PhotoCropEditor: UIViewControllerRepresentable {
    let image: UIImage
    let purpose: PhotoEditingPurpose
    let completion: (Result<EditedMedia?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> TOCropViewController {
        let controller = TOCropViewController(image: image)
        // SwiftUI owns the enclosing workspace's bar visibility. The crop
        // controller must not capture and later restore that same bar state.
        controller.hidesNavigationBar = false
        controller.delegate = context.coordinator
        controller.title = localized("Edit photo")
        controller.doneButtonTitle = localized("Done"); controller.cancelButtonTitle = localized("Cancel")
        if purpose == .avatar {
            controller.aspectRatioPreset = .presetSquare
            controller.aspectRatioLockEnabled = true
            controller.resetAspectRatioEnabled = false
            controller.aspectRatioPickerButtonHidden = true
        }
        controller.loadViewIfNeeded()
        controller.view.accessibilityIdentifier = purpose == .avatar ? "photo-editing-avatar" : "photo-editing-attachment"
        controller.toolbar.doneTextButton.accessibilityIdentifier = "photo-edit-done"
        controller.toolbar.cancelTextButton.accessibilityIdentifier = "photo-edit-cancel"
        controller.toolbar.rotateCounterclockwiseButton.accessibilityLabel = localized("Rotate photo")
        controller.toolbar.rotateCounterclockwiseButton.accessibilityIdentifier = "photo-edit-rotate"
        controller.toolbar.clampButton.accessibilityLabel = localized("Aspect ratio")
        controller.toolbar.clampButton.accessibilityIdentifier = "photo-edit-aspect-ratio"
        return controller
    }
    func updateUIViewController(_ controller: TOCropViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: TOCropViewController, coordinator: Coordinator) { controller.delegate = nil; coordinator.finished = true }

    @MainActor final class Coordinator: NSObject, @preconcurrency TOCropViewControllerDelegate {
        let parent: PhotoCropEditor
        var finished = false
        init(parent: PhotoCropEditor) { self.parent = parent }
        @objc(cropViewController:didCropToImage:withRect:angle:)
        func cropViewController(_ cropViewController: TOCropViewController, didCropTo image: UIImage, with cropRect: CGRect, angle: Int) {
            guard !finished else { return }; finished = true
            do { parent.completion(.success(.photo(try EditedPhoto.encode(image, purpose: parent.purpose)))) }
            catch { parent.completion(.failure(error)) }
        }
        func cropViewController(_ cropViewController: TOCropViewController, didFinishCancelled cancelled: Bool) {
            guard !finished else { return }; finished = true
            parent.completion(.success(nil))
        }
    }
}

struct VideoTrimEditor: UIViewControllerRepresentable {
    let file: MediaEditingFile
    let maximumDuration: TimeInterval
    let completion: (Result<EditedMedia?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> UIVideoEditorController {
        let controller = UIVideoEditorController()
        controller.videoPath = file.url.path
        controller.videoQuality = .typeHigh
        controller.videoMaximumDuration = maximumDuration
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: UIVideoEditorController, context: Context) {}
    static func dismantleUIViewController(_ controller: UIVideoEditorController, coordinator: Coordinator) { controller.delegate = nil; coordinator.finished = true }

    @MainActor final class Coordinator: NSObject, UINavigationControllerDelegate, UIVideoEditorControllerDelegate {
        let parent: VideoTrimEditor
        var finished = false
        init(parent: VideoTrimEditor) { self.parent = parent }
        func videoEditorController(_ editor: UIVideoEditorController, didSaveEditedVideoToPath path: String) {
            let output = URL(fileURLWithPath: path)
            defer { if output != parent.file.url { try? FileManager.default.removeItem(at: output) } }
            guard !finished else { return }; finished = true
            do { parent.completion(.success(.video(try MediaEditingFile(copying: output)))) }
            catch { parent.completion(.failure(error)) }
        }
        func videoEditorControllerDidCancel(_ editor: UIVideoEditorController) {
            guard !finished else { return }; finished = true
            parent.completion(.success(nil))
        }
        func videoEditorController(_ editor: UIVideoEditorController, didFailWithError error: Error) {
            guard !finished else { return }; finished = true
            parent.completion(.failure(error))
        }
    }
}
