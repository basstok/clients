import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

// Source references and
// transient bytes only; neither side of this transport manufactures an Asset.
struct XenForoPostAttachment: Decodable, Equatable, Sendable {
    let thread: XenForoThreadID
    let post: XenForoPostID
    let attachment: XenForoAttachmentID
    let name: String
    private enum Keys: String, CodingKey { case thread, post, attachment, name }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["thread", "post", "attachment", "name"] else { throw BasstokTransportError.invalidResponse }
        for key in ["thread", "post", "attachment"] {
            let identity = try raw.superDecoder(forKey: WebsiteReplyKey(stringValue: key)!).container(keyedBy: WebsiteReplyKey.self)
            guard Set(identity.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
        }
        let fields = try decoder.container(keyedBy: Keys.self)
        thread = try fields.decode(XenForoThreadID.self, forKey: .thread)
        post = try fields.decode(XenForoPostID.self, forKey: .post)
        attachment = try fields.decode(XenForoAttachmentID.self, forKey: .attachment)
        name = try fields.decode(String.self, forKey: .name)
        guard validXenForoID(thread.value), post.value.hasPrefix("post-"), validXenForoID(String(post.value.dropFirst(5))),
              attachment.value.hasPrefix("attachment-"), validXenForoID(String(attachment.value.dropFirst(11))),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw BasstokTransportError.invalidResponse }
    }
}

// Exact source types,
// never a canonical Chat/Message or an identity recovered from a locator.
struct XenForoConversationMessageAttachment: Decodable, Equatable, Sendable {
    let conversation: XenForoConversationID
    let message: XenForoConversationMessageID
    let attachment: XenForoAttachmentID
    let name: String
    private enum Keys: String, CodingKey { case conversation, message, attachment, name }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["conversation", "message", "attachment", "name"] else { throw BasstokTransportError.invalidResponse }
        for key in ["conversation", "message", "attachment"] {
            let identity = try raw.superDecoder(forKey: WebsiteReplyKey(stringValue: key)!).container(keyedBy: WebsiteReplyKey.self)
            guard Set(identity.allKeys.map(\.stringValue)) == ["value"] else { throw BasstokTransportError.invalidResponse }
        }
        let fields = try decoder.container(keyedBy: Keys.self)
        conversation = try fields.decode(XenForoConversationID.self, forKey: .conversation)
        message = try fields.decode(XenForoConversationMessageID.self, forKey: .message)
        attachment = try fields.decode(XenForoAttachmentID.self, forKey: .attachment)
        name = try fields.decode(String.self, forKey: .name)
        guard validXenForoID(conversation.value), message.value.hasPrefix("convMessage-"), validXenForoID(String(message.value.dropFirst(12))),
              attachment.value.hasPrefix("attachment-"), validXenForoID(String(attachment.value.dropFirst(11))),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw BasstokTransportError.invalidResponse }
    }
}

enum WebsiteAttachment: Decodable, Equatable, Sendable {
    case post(XenForoPostAttachment), conversationMessage(XenForoConversationMessageAttachment)
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        switch Set(raw.allKeys.map(\.stringValue)) {
        case ["thread", "post", "attachment", "name"]: self = .post(try XenForoPostAttachment(from: decoder))
        case ["conversation", "message", "attachment", "name"]: self = .conversationMessage(try XenForoConversationMessageAttachment(from: decoder))
        default: throw BasstokTransportError.invalidResponse
        }
    }
    var parent: XenForoResource {
        switch self { case .post(let value): .thread(value.thread); case .conversationMessage(let value): .conversation(value.conversation) }
    }
    var message: WebsiteMessageIdentity {
        switch self { case .post(let value): .post(value.post); case .conversationMessage(let value): .conversationMessage(value.message) }
    }
    var attachment: XenForoAttachmentID {
        switch self { case .post(let value): value.attachment; case .conversationMessage(let value): value.attachment }
    }
    var name: String {
        switch self { case .post(let value): value.name; case .conversationMessage(let value): value.name }
    }
    func isListed(on page: WebsiteReaderPage) -> Bool {
        guard page.state == .ready, page.resource == parent,
              page.messages.contains(where: { $0.source == message && $0.attachments.contains(self) }) else { return false }
        switch self {
        case .post: return page.kind == .discussion
        case .conversationMessage: return page.kind == .privateConversation && page.verifiedSourceName != nil
        }
    }
}

enum WebsiteAttachmentMediaType: String, Sendable {
    case pdf = "application/pdf", jpeg = "image/jpeg", png = "image/png", gif = "image/gif", webp = "image/webp"
    case text = "text/plain", csv = "text/csv", zip = "application/zip", word = "application/msword"
    case excel = "application/vnd.ms-excel", powerpoint = "application/vnd.ms-powerpoint"
    case docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    case xlsx = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    case pptx = "application/vnd.openxmlformats-officedocument.presentationml.presentation"
    case rtf = "application/rtf", binary = "application/octet-stream"
    var fileExtension: String {
        switch self {
        case .pdf: "pdf"
        case .jpeg: "jpg"
        case .png: "png"
        case .gif: "gif"
        case .webp: "webp"
        case .text: "txt"
        case .csv: "csv"
        case .zip: "zip"
        case .word: "doc"
        case .excel: "xls"
        case .powerpoint: "ppt"
        case .docx: "docx"
        case .xlsx: "xlsx"
        case .pptx: "pptx"
        case .rtf: "rtf"
        case .binary: "bin"
        }
    }
}
struct WebsiteAttachmentPayload: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    let data: Data
    let mediaType: WebsiteAttachmentMediaType
    func writeTemporaryFile(named name: String) throws -> URL {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { throw BasstokTransportError.payloadTooLarge }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
            var safe = String(name.filter { $0 != "/" && $0 != ":" && $0 != "\\" &&
                !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(180))
            while safe.utf8.count > 180 { safe.removeLast() }
            if let dot = safe.lastIndex(of: "."), dot != safe.startIndex { safe = String(safe[..<dot]) }
            if safe.isEmpty || safe == "." || safe == ".." { safe = "Attachment" }
            let file = directory.appendingPathComponent(safe + "." + mediaType.fileExtension, isDirectory: false)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            return file
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
}
enum WebsiteAttachmentPreview {
    case loading(WebsiteAttachment, pageURL: String), unavailable(WebsiteAttachment, pageURL: String)
    case ready(WebsiteAttachment, pageURL: String, fileURL: URL)
    var attachment: WebsiteAttachment {
        switch self { case .loading(let value, _), .unavailable(let value, _), .ready(let value, _, _): value }
    }
    var pageURL: String {
        switch self { case .loading(_, let url), .unavailable(_, let url), .ready(_, let url, _): url }
    }
    var fileURL: URL? { if case .ready(_, _, let url) = self { url } else { nil } }
}

@MainActor struct WebsiteAttachmentRows: View {
    @Environment(AppState.self) private var state
    @Bindable var owner: WebsiteReaderOwner
    let link: LinkedWebsite
    let page: WebsiteReaderPage
    let attachments: [WebsiteAttachment]
    var body: some View {
        ForEach(attachments, id: \.attachment) { attachment in
            Button { owner.openAttachment(attachment, on: page, in: state) } label: {
                SwiftUI.Label(attachment.name, systemImage: "paperclip")
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel(Text(verbatim: attachment.name))
            .accessibilityHint(localized("Preview attachment from {0}", link.name))
            .accessibilityIdentifier("website-attachment-" + attachment.attachment.value)
            if owner.attachmentPreview?.attachment == attachment {
                switch owner.attachmentPreview {
                case .loading: ProgressView().accessibilityLabel(localized("Loading attachment"))
                case .unavailable:
                    Text(localized("Attachment unavailable. Try again or open the website."))
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("website-attachment-unavailable")
                case .ready, .none: EmptyView()
                }
            }
        }
    }
}

// The native draft keeps
// local bytes only. Source actions, cookies, CSRF and hashes never reach iOS.
struct XenForoAttachmentUploadAvailability: Decodable, Equatable, Sendable {
    let extensions: [String]
    let maximum_file_bytes: Int
    let maximum_total_bytes: Int
    let maximum_count: Int
    private enum Keys: String, CodingKey { case extensions, maximum_file_bytes, maximum_total_bytes, maximum_count }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["extensions", "maximum_file_bytes", "maximum_total_bytes", "maximum_count"] else {
            throw BasstokTransportError.invalidResponse
        }
        let fields = try decoder.container(keyedBy: Keys.self)
        extensions = try fields.decode([String].self, forKey: .extensions)
        maximum_file_bytes = try fields.decode(Int.self, forKey: .maximum_file_bytes)
        maximum_total_bytes = try fields.decode(Int.self, forKey: .maximum_total_bytes)
        maximum_count = try fields.decode(Int.self, forKey: .maximum_count)
        guard (1...4).contains(maximum_count), (1...WebsiteAttachmentPayload.maximumBytes).contains(maximum_file_bytes),
              (1...WebsiteAttachmentPayload.maximumBytes).contains(maximum_total_bytes), extensions.count <= 128,
              extensions.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 31 && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) } })
        else { throw BasstokTransportError.invalidResponse }
    }
    func admits(_ attachments: [UploadAttachment]) -> Bool {
        guard attachments.count <= maximum_count else { return false }
        var total = 0
        for file in attachments {
            guard let data = file.data, !data.isEmpty, data.count <= maximum_file_bytes,
                  data.count <= maximum_total_bytes - total, file.name.utf8.count <= 256,
                  !file.name.isEmpty, file.name != ".", file.name != "..",
                  !file.name.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\"" || $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }),
                  extensions.isEmpty || extensions.contains((file.name as NSString).pathExtension.lowercased()) else { return false }
            total += data.count
        }
        return true
    }
}
struct WebsiteOutgoingAttachment: Encodable, Sendable {
    let name: String
    let media_type: String
    let data_base64: String
    init(_ file: UploadAttachment) {
        name = file.name; media_type = file.mediaType; data_base64 = file.data?.base64EncodedString() ?? ""
    }
}

// Transient picker interaction, shared by the three existing external drafts.
// The caller still owns exact source/draft admission and the unsent attachment.
@MainActor @Observable final class WebsiteAttachmentSelection {
    let media = MediaLibraryEditing()
    var files = false
    var failure: String?
    var camera = false
    var busy: Bool { media.operation != nil || media.presented || media.request != nil || files || camera }
    func cancel() { media.cancel(); files = false; camera = false; failure = nil }
}

struct WebsiteAttachmentMenu: View {
    @Environment(AppState.self) private var state
    let selection: WebsiteAttachmentSelection
    let enabled: Bool
    var symbol = "plus"
    var body: some View {
        Menu {
            Button(localized("Photos"), systemImage: "photo") { selection.media.choose(state: state) }
            Button(localized("Camera"), systemImage: "camera") { selection.camera = true }
            Button(localized("Files"), systemImage: "folder") { selection.files = true }
        } label: {
            SwiftUI.Label(localized("Add attachment"), systemImage: symbol)
                .labelStyle(.iconOnly).font(.system(size: 22)).frame(width: 44, height: 44)
        }
        .disabled(!enabled || selection.busy)
        .accessibilityIdentifier("website-add-attachment")
    }
}

struct WebsiteAttachmentDraftRows: View {
    @Environment(AppState.self) private var state
    let attachments: [UploadAttachment]
    let selection: WebsiteAttachmentSelection
    let editable: Bool
    let isCurrent: @MainActor () -> Bool
    let remove: (String) -> Void
    var body: some View {
        ForEach(attachments) { attachment in
            HStack(alignment: .top) {
                AttachmentDraftPreview(attachment: attachment) {
                    guard editable, isCurrent() else { return }
                    selection.media.edit(attachment, state: state, isCurrent: isCurrent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(localized("Remove attachment"), systemImage: "xmark.circle.fill") { remove(attachment.id) }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    .accessibilityIdentifier("website-remove-attachment")
            }.disabled(!editable || selection.busy)
        }
        if let failure = selection.failure {
            Text(verbatim: failure).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("website-attachment-selection-error")
        }
    }
}

struct WebsiteAttachmentSelectionModifier: ViewModifier {
    @Environment(AppState.self) private var state
    @Bindable var selection: WebsiteAttachmentSelection
    let identity: UUID
    let isCurrent: @MainActor () -> Bool
    let receive: (UploadAttachment, UploadAttachment?) -> Bool
    func body(content: Self.Content) -> some View {
        let original = selection.media.request?.original
        content
            .modifier(MediaLibraryEditor(editor: selection.media) { media, fence in
                guard isCurrent(), state.canPublishPresentation(fence) else { return }
                do {
                    let file: UploadAttachment
                    switch media {
                    case .photo(let data):
                        file = UploadAttachment(id: UUID().uuidString, name: "Photo.jpg", mediaType: "image/jpeg", data: data)
                    case .video(let editingFile):
                        let owned = try MediaEditingFile(copying: editingFile.url, maximumBytes: WebsiteAttachmentPayload.maximumBytes)
                        let type = UTType(filenameExtension: owned.url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        file = UploadAttachment(id: UUID().uuidString, name: "Video." + owned.url.pathExtension,
                                                mediaType: type, data: try Data(contentsOf: owned.url))
                    }
                    guard isCurrent(), state.canPublishPresentation(fence) else { return }
                    let replacing: UploadAttachment?
                    if case .attachment(let file)? = original { replacing = file } else { replacing = nil }
                    accept(file, replacing: replacing)
                } catch { selection.failure = localized("This file is too large or unavailable. Choose another file.") }
            })
            .fileImporter(isPresented: $selection.files, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                guard isCurrent(), case .success(let urls) = result, let source = urls.first else { return }
                do {
                    let file = try MediaEditingFile(copying: source, maximumBytes: WebsiteAttachmentPayload.maximumBytes)
                    let type = UTType(filenameExtension: source.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    accept(UploadAttachment(id: UUID().uuidString, name: source.lastPathComponent,
                                            mediaType: type, data: try Data(contentsOf: file.url)))
                } catch { selection.failure = localized("This file is too large or unavailable. Choose another file.") }
            }
            .sheet(isPresented: $selection.camera) {
                CameraMoviePicker(photoOnly: false, startsWithPhoto: true, capturedPhoto: { data in
                    accept(UploadAttachment(id: UUID().uuidString, name: "Photo.jpg", mediaType: "image/jpeg", data: data))
                }) { source in
                    defer { try? FileManager.default.removeItem(at: source) }
                    guard isCurrent() else { return }
                    do {
                        let file = try MediaEditingFile(copying: source, maximumBytes: WebsiteAttachmentPayload.maximumBytes)
                        let type = UTType(filenameExtension: source.pathExtension)?.preferredMIMEType ?? "video/mp4"
                        accept(UploadAttachment(id: UUID().uuidString, name: "Video." + source.pathExtension,
                                                mediaType: type, data: try Data(contentsOf: file.url)))
                    } catch { selection.failure = localized("This file is too large or unavailable. Choose another file.") }
                }.ignoresSafeArea()
            }
            .onChange(of: identity) { selection.cancel() }
            .onChange(of: isCurrent()) { _, current in if !current { selection.cancel() } }
            .onDisappear { selection.cancel() }
    }
    private func accept(_ attachment: UploadAttachment, replacing original: UploadAttachment? = nil) {
        guard isCurrent() else { return }
        selection.failure = receive(attachment, original) ? nil : localized("This file exceeds this website’s attachment limits or isn’t an allowed file type.")
    }
}
