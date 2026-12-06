import CryptoKit
import Darwin
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import UIKit

fileprivate final class IncomingShareLease: Sendable, Equatable {
    let descriptor: Int32
    init(_ root: URL) throws {
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw IncomingShareError.changedFile }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw IncomingShareError.changedFile }
    }
    deinit { close(descriptor) }
    static func == (left: IncomingShareLease, right: IncomingShareLease) -> Bool { left === right }
}

struct IncomingShareFile: Equatable, Sendable {
    let root: URL
    let device: Int32
    let inode: UInt64
    let name: String
    let mediaType: String
    let size: UInt64
    let sha256: String
    fileprivate let lease: IncomingShareLease
    var url: URL { root.appendingPathComponent("attachment") }

    fileprivate func openRoot() throws -> Int32 {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw IncomingShareError.changedFile }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == device, info.st_ino == inode,
              info.st_mode & 0o777 == 0o700 else { close(descriptor); throw IncomingShareError.changedFile }
        return descriptor
    }
    func bytes() throws -> Data {
        try Task.checkCancellation()
        let root = try openRoot(); defer { close(root) }
        let descriptor = openat(root, "attachment", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw IncomingShareError.changedFile }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true); defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              before.st_mode & 0o777 == 0o600, before.st_nlink == 1, before.st_size == size,
              size <= IncomingSharePayload.maximumFileBytes else { throw IncomingShareError.changedFile }
        let bytes = try file.read(upToCount: Int(size) + 1) ?? Data()
        guard UInt64(bytes.count) == size, fstat(descriptor, &after) == 0,
              before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              IncomingSharePayload.digest(bytes) == sha256 else { throw IncomingShareError.changedFile }
        let selected = try openRoot(); close(selected)
        var current = stat()
        guard fstatat(root, "attachment", &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == before.st_dev, current.st_ino == before.st_ino, current.st_mode == before.st_mode,
              current.st_nlink == 1 else { throw IncomingShareError.changedFile }
        try Task.checkCancellation()
        return bytes
    }

    // A disposable first-frame preview,
    // never a replacement for the selected bytes used by Asset delivery.
    func photoThumbnail() throws -> CGImage? {
        try Task.checkCancellation()
        guard mediaType.hasPrefix("image/") else { return nil }
        let data = try bytes()
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              [UTType.jpeg, .png, .heic, .heif, .gif, .tiff, .bmp, .webP].contains(where: { type.conforms(to: $0) }),
              CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 16_384, height <= 16_384,
              width * height <= 64_000_000 else { return nil }
        try Task.checkCancellation()
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
        try Task.checkCancellation()
        guard let thumbnail, thumbnail.width > 0, thumbnail.height > 0,
              thumbnail.width <= 512, thumbnail.height <= 512,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return thumbnail
    }

    func discard() throws {
        let descriptor = try openRoot(); defer { close(descriptor) }
        guard unlinkat(descriptor, "attachment", 0) == 0 || errno == ENOENT else { throw IncomingShareError.changedFile }
        let current = try openRoot(); close(current)
        guard rmdir(root.path) == 0 else { throw IncomingShareError.changedFile }
    }
    static func removeAbandoned(in parent: URL) throws {
        let parent = parent.resolvingSymlinksInPath()
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw IncomingShareError.unavailable }
        guard let stream = fdopendir(descriptor) else { close(descriptor); throw IncomingShareError.unavailable }
        defer { closedir(stream) }
        var visited = 0
        while visited < 64, let entry = readdir(stream) {
            visited += 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingUTF8: $0) }
            }
            guard let name, name.hasPrefix("incoming-share-"), UUID(uuidString: String(name.dropFirst(15))) != nil else { continue }
            let root = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { continue }
            defer { close(root) }
            guard flock(root, LOCK_EX | LOCK_NB) == 0 else { continue }
            var actual = stat(), selected = stat()
            guard fstat(root, &actual) == 0, actual.st_uid == geteuid(), actual.st_mode & 0o777 == 0o700,
                  fstatat(descriptor, name, &selected, AT_SYMLINK_NOFOLLOW) == 0,
                  actual.st_dev == selected.st_dev, actual.st_ino == selected.st_ino else { continue }
            _ = unlinkat(root, "attachment", 0)
            _ = unlinkat(descriptor, name, AT_REMOVEDIR)
        }
    }
}

struct IncomingSharePayload: Equatable, Sendable {
    static let maximumFileBytes: UInt64 = 8 * 1024 * 1024
    static let maximumTextBytes = 65536
    let text: String
    let file: IncomingShareFile?
    var valid: Bool { text.utf8.count <= Self.maximumTextBytes && !text.contains("\0") && (!text.isEmpty || file != nil) }
    func discard() { try? file?.discard() }
    static func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    static func plainText(_ text: String) throws -> Self {
        let value = Self(text: text, file: nil)
        guard value.valid else { throw IncomingShareError.tooLarge }
        return value
    }
    static func webURL(_ url: URL) throws -> Self {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 8192 else { throw IncomingShareError.unsupported }
        return try plainText(url.absoluteString)
    }
    static func webURLRepresentation(_ bytes: Data) throws -> Self {
        // Bound the provider envelope before text or Foundation decoding. The
        // resulting URL still has the independent 8192-byte policy above.
        guard !bytes.isEmpty, bytes.count <= maximumTextBytes else { throw IncomingShareError.tooLarge }
        let prefix = String(decoding: bytes.prefix(8), as: UTF8.self).lowercased()
        if prefix.hasPrefix("https://") || prefix.hasPrefix("http://") {
            // public.url may contain the literal UTF-8 URL, not an NSURL
            // archive. Do not let archive interpretation change query text.
            guard bytes.count <= 8192, !bytes.contains(where: { $0 <= 32 || $0 == 127 }),
                  let text = String(validating: bytes, as: UTF8.self),
                  let url = URL(string: text, encodingInvalidCharacters: false) else { throw IncomingShareError.invalidInput }
            return try webURL(url)
        }
        // Keep Foundation's own reader for its encoded URL representation;
        // never decode arbitrary classes or try another provider type.
        let url = try NSURL.object(withItemProviderData: bytes, typeIdentifier: UTType.url.identifier)
        return try webURL(url as URL)
    }
    static func copy(_ source: URL, mediaType: String, parent: URL = FileManager.default.temporaryDirectory,
                     check: () throws -> Void = { try Task.checkCancellation() }) throws -> Self {
        try check()
        let name = source.lastPathComponent
        guard source.isFileURL, !name.isEmpty, name.utf8.count <= 256, name != ".", name != "..",
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              mediaType.utf8.count <= 128, mediaType.contains("/"), !mediaType.contains("\r"), !mediaType.contains("\n") else { throw IncomingShareError.invalidInput }
        let descriptor = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw IncomingShareError.invalidInput }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true); defer { try? input.close() }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), before.st_size > 0 else { throw IncomingShareError.invalidInput }
        guard before.st_size <= maximumFileBytes else { throw IncomingShareError.tooLarge }
        let root = parent.resolvingSymlinksInPath().appendingPathComponent("incoming-share-" + UUID().uuidString, isDirectory: true)
        guard mkdir(root.path, 0o700) == 0 else { throw IncomingShareError.unavailable }
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else { throw IncomingShareError.unavailable }
        let lease = try IncomingShareLease(root)
        let provisional = IncomingShareFile(root: root, device: rootInfo.st_dev, inode: rootInfo.st_ino, name: name,
            mediaType: mediaType, size: 0, sha256: "", lease: lease)
        let rootFD = try provisional.openRoot()
        defer { close(rootFD) }
        var result: IncomingShareFile?
        defer { if result == nil { try? provisional.discard() } }
        let output = openat(rootFD, "attachment", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw IncomingShareError.unavailable }
        let target = FileHandle(fileDescriptor: output, closeOnDealloc: true); defer { try? target.close() }
        var count: UInt64 = 0, hash = SHA256()
        while let bytes = try input.read(upToCount: 65536), !bytes.isEmpty {
            try check()
            guard UInt64(bytes.count) <= UInt64(before.st_size) - count else { throw IncomingShareError.changedFile }
            try target.write(contentsOf: bytes); count += UInt64(bytes.count); hash.update(data: bytes)
        }
        guard fstat(descriptor, &after) == 0, count == before.st_size,
              before.st_nlink == after.st_nlink, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw IncomingShareError.changedFile }
        var selected = stat()
        guard lstat(source.path, &selected) == 0, selected.st_dev == before.st_dev, selected.st_ino == before.st_ino,
              selected.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw IncomingShareError.changedFile }
        try target.close(); try check()
        let file = IncomingShareFile(root: root, device: rootInfo.st_dev, inode: rootInfo.st_ino, name: name, mediaType: mediaType,
            size: count, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), lease: lease)
        _ = try file.bytes(); result = file
        return Self(text: "", file: file)
    }
}


struct IncomingSharePreparationDiagnostic: Equatable, Sendable {
    enum Count: String, Sendable {
        case unknown, zero, one, multiple
        init(_ count: Int) { self = count == 0 ? .zero : count == 1 ? .one : .multiple }
    }
    enum Representation: String, Sendable { case none, imageFile, dataFile, scopedFileURL, webURL, text }
    enum PublicType: String, CaseIterable, Sendable {
        case url = "public.url", fileURL = "public.file-url", text = "public.text"
        case plainText = "public.plain-text", utf8Text = "public.utf8-plain-text"
        case image = "public.image", jpeg = "public.jpeg", png = "public.png", heic = "public.heic"
        case pdf = "com.adobe.pdf", html = "public.html", webArchive = "com.apple.webarchive", data = "public.data"
    }
    enum OfferedType: Equatable, Sendable {
        case known(PublicType), other
        var summary: String { if case .known(let type) = self { type.rawValue } else { "other" } }
    }
    struct Provider: Equatable, Sendable {
        enum Step: String, Sendable { case none, cleanup, selection, loading, received, validating, decodingURL, securityScope, copying, complete }
        enum Loader: String, Sendable { case none, file, item, data }
        enum Value: String, Sendable {
            case none, url, string, data, other
            init(_ item: Any?) {
                guard let item else { self = .none; return }
                switch item {
                case is URL, is NSURL: self = .url
                case is String, is NSString: self = .string
                case is Data, is NSData: self = .data
                default: self = .other
                }
            }
        }
        enum Failure: String, Sendable {
            case none, itemUnavailable, unavailableCoercion, unexpectedValueClass, providerUnknown
            case validation, cancelled, cocoa, urlLoading, posix, other
            init(_ error: any Error) {
                if error is IncomingShareError { self = .validation; return }
                if error is CancellationError { self = .cancelled; return }
                let value = error as NSError
                switch value.domain {
                case NSItemProvider.errorDomain:
                    switch NSItemProvider.ErrorCode(rawValue: value.code) {
                    case .itemUnavailableError: self = .itemUnavailable
                    case .unavailableCoercionError: self = .unavailableCoercion
                    case .unexpectedValueClassError: self = .unexpectedValueClass
                    case .unknownError: self = .providerUnknown
                    default: self = .other
                    }
                case NSCocoaErrorDomain: self = .cocoa
                case NSURLErrorDomain: self = .urlLoading
                case NSPOSIXErrorDomain: self = .posix
                default: self = .other
                }
            }
        }
        var step = Step.none
        var loader = Loader.none
        var requestedType: OfferedType?
        var value = Value.none
        var failure = Failure.none
        var summary: String {
            "step=\(step.rawValue) loader=\(loader.rawValue) requested=\(requestedType?.summary ?? "none") " +
                "value=\(value.rawValue) failure=\(failure.rawValue)"
        }
    }
    var items = Count.unknown
    var providers = Count.unknown
    private(set) var types: [PublicType] = []
    private(set) var otherTypes = Count.unknown
    private(set) var order: [OfferedType] = []
    private(set) var orderTruncated = false
    var representation = Representation.none
    var provider = Provider()

    mutating func inspect(_ provider: NSItemProvider) {
        let identifiers = provider.registeredTypeIdentifiers
        types = PublicType.allCases.filter { identifiers.contains($0.rawValue) }
        // Registration order chooses the current loader. Keep its first eight
        // positions, including redacted private UTIs, rather than sorting them.
        order = identifiers.prefix(8).map { PublicType(rawValue: $0).map(OfferedType.known) ?? .other }
        orderTruncated = identifiers.count > 8
        var unknown = 0
        for identifier in identifiers where PublicType(rawValue: identifier) == nil {
            unknown += 1
            if unknown == 2 { break }
        }
        otherTypes = .init(unknown)
    }
    var summary: String {
        let offered = otherTypes == .unknown ? "uninspected" : types.map(\.rawValue).joined(separator: ",")
        let value = "items=\(items.rawValue) providers=\(providers.rawValue) types=\(offered) " +
            "otherTypes=\(otherTypes.rawValue) order=\(order.map(\.summary).joined(separator: ",")) " +
            "orderTruncated=\(orderTruncated) representation=\(representation.rawValue) \(provider.summary)"
        return value
    }
}

struct IncomingSharePreparationFailure: Error, Equatable, Sendable {
    enum Phase: String, Sendable { case selectedContext, inputShape, provider, stale }
    enum Category: String, Sendable { case missing, invalid, multiple, unsupported, unavailable, tooLarge, changed }
    let phase: Phase
    let category: Category
    let diagnostic: IncomingSharePreparationDiagnostic
    var summary: String { "phase=\(phase.rawValue) category=\(category.rawValue) \(diagnostic.summary)" }
    var title: String {
        switch phase {
        case .selectedContext: "Open Basstok to share"
        case .inputShape: "Share one item"
        case .provider: "This item couldn’t be prepared"
        case .stale: "Open Basstok again"
        }
    }
    var message: String {
        switch phase {
        case .selectedContext, .stale: "Open Basstok, then try sharing again. Nothing was sent."
        case .inputShape: "Choose one text, link, photo or file, then share it again. Nothing was sent."
        case .provider: "Try sharing the item again. Files up to 8 MB are supported. Nothing was sent."
        }
    }
    static func category(_ error: any Error) -> Category {
        switch error as? IncomingShareError {
        case .unsupported: .unsupported
        case .tooLarge: .tooLarge
        case .invalidInput: .invalid
        case .stale, .changedFile: .changed
        default: error is DecodingError ? .invalid : .unavailable
        }
    }
}

enum IncomingSharePreparation {
    @MainActor static func load(_ input: [Any]?, readContext: @Sendable () throws -> IncomingShareContext?,
                               parent: URL = FileManager.default.temporaryDirectory) async throws
        -> (context: IncomingShareContext, payload: IncomingSharePayload, diagnostic: IncomingSharePreparationDiagnostic) {
        try Task.checkCancellation()
        var diagnostic = IncomingSharePreparationDiagnostic()
        diagnostic.items = .init(input?.count ?? 0)
        let selected: IncomingShareContext?
        do { selected = try readContext() }
        catch { throw IncomingSharePreparationFailure(phase: .selectedContext,
            category: IncomingSharePreparationFailure.category(error), diagnostic: diagnostic) }
        guard let context = selected else {
            throw IncomingSharePreparationFailure(phase: .selectedContext, category: .missing, diagnostic: diagnostic)
        }
        func currentContext() throws {
            try Task.checkCancellation()
            let current: IncomingShareContext?
            do { current = try readContext() }
            catch { throw IncomingSharePreparationFailure(phase: .stale,
                category: IncomingSharePreparationFailure.category(error), diagnostic: diagnostic) }
            guard current == context else {
                throw IncomingSharePreparationFailure(phase: .stale, category: .changed, diagnostic: diagnostic)
            }
            try Task.checkCancellation()
        }
        func readProvider(_ provider: NSItemProvider, urlOnly: Bool = false) async throws -> IncomingSharePayload {
            diagnostic.inspect(provider)
            do {
                return try await IncomingShareIntake.load(provider, parent: parent, urlOnly: urlOnly,
                    selected: { diagnostic.representation = $0 }, observed: { diagnostic.provider = $0 })
            } catch {
                if error is CancellationError { throw error }
                throw IncomingSharePreparationFailure(phase: .provider,
                    category: IncomingSharePreparationFailure.category(error), diagnostic: diagnostic)
            }
        }
        let payload: IncomingSharePayload
        if let input, input.count == 2,
           let first = input[0] as? NSExtensionItem, let second = input[1] as? NSExtensionItem {
            // Exactly two URL-only items are read independently. Capture the
            // provider snapshot once; reject added items, providers or types.
            let firstProviders = first.attachments ?? [], secondProviders = second.attachments ?? []
            guard firstProviders.count == 1, secondProviders.count == 1,
                  firstProviders[0].registeredTypeIdentifiers == [UTType.url.identifier],
                  secondProviders[0].registeredTypeIdentifiers == [UTType.url.identifier] else {
                throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
            }
            func snapshotText(_ text: NSAttributedString?) throws -> NSAttributedString? {
                guard let text else { return nil }
                guard text.length <= IncomingSharePayload.maximumTextBytes else {
                    throw IncomingSharePreparationFailure(phase: .provider, category: .tooLarge, diagnostic: diagnostic)
                }
                var hasAttachment = false
                text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                    if value != nil { hasAttachment = true; stop.pointee = true }
                }
                guard !hasAttachment, !text.string.contains("\u{FFFC}"),
                      let snapshot = text.copy() as? NSAttributedString else {
                    throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
                }
                return snapshot
            }
            let texts = try [snapshotText(first.attributedContentText), snapshotText(second.attributedContentText)]
            func shapeUnchanged() -> Bool {
                let firstNow = first.attachments ?? [], secondNow = second.attachments ?? []
                return firstNow.count == 1 && secondNow.count == 1 &&
                    firstNow[0].registeredTypeIdentifiers == [UTType.url.identifier] &&
                    secondNow[0].registeredTypeIdentifiers == [UTType.url.identifier] &&
                    firstProviders[0].registeredTypeIdentifiers == [UTType.url.identifier] &&
                    secondProviders[0].registeredTypeIdentifiers == [UTType.url.identifier]
            }
            diagnostic.providers = .multiple
            let firstPayload = try await readProvider(firstProviders[0], urlOnly: true)
            defer { firstPayload.discard() }
            try currentContext()
            guard shapeUnchanged() else {
                throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
            }
            let secondPayload = try await readProvider(secondProviders[0], urlOnly: true)
            defer { secondPayload.discard() }
            try currentContext()
            let sameURL = firstPayload.text.utf8.elementsEqual(secondPayload.text.utf8)
            guard firstPayload.file == nil, secondPayload.file == nil, shapeUnchanged() else {
                throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
            }
            // Preserve distinct exact link and text values in review; collapse
            // only whole values with byte-for-byte identical UTF-8.
            var pieces = [firstPayload.text]
            if !sameURL { pieces.append(secondPayload.text) }
            for text in texts {
                guard let text, text.length > 0 else { continue }
                var unsupported = false
                let range = NSRange(location: 0, length: text.length)
                // Hidden links are additional content; only links already
                // represented by one of the two selected URLs are accepted.
                text.enumerateAttribute(.link, in: range) { value, _, stop in
                    guard let value else { return }
                    let link = (value as? URL)?.absoluteString ?? (value as? String)
                    if link.map({ candidate in
                        candidate.utf8.elementsEqual(firstPayload.text.utf8) ||
                            candidate.utf8.elementsEqual(secondPayload.text.utf8)
                    }) != true { unsupported = true; stop.pointee = true }
                }
                let value = text.string
                guard !unsupported else {
                    throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
                }
                if !pieces.contains(where: { $0.utf8.elementsEqual(value.utf8) }) { pieces.append(value) }
            }
            do { payload = try .plainText(pieces.joined(separator: "\n")) }
            catch { throw IncomingSharePreparationFailure(phase: .provider,
                category: IncomingSharePreparationFailure.category(error), diagnostic: diagnostic) }
        } else {
            guard let input, input.count == 1, let item = input[0] as? NSExtensionItem else {
                throw IncomingSharePreparationFailure(phase: .inputShape,
                    category: diagnostic.items == .multiple ? .multiple : .invalid, diagnostic: diagnostic)
            }
            let providers = item.attachments ?? []
            diagnostic.providers = .init(providers.count)
            guard providers.count <= 1 else {
                throw IncomingSharePreparationFailure(phase: .inputShape, category: .multiple, diagnostic: diagnostic)
            }
            if let provider = providers.first {
                payload = try await readProvider(provider)
            } else {
                guard let text = item.attributedContentText?.string, !text.isEmpty else {
                    throw IncomingSharePreparationFailure(phase: .inputShape, category: .missing, diagnostic: diagnostic)
                }
                diagnostic.representation = .text
                do { payload = try .plainText(text) }
                catch { throw IncomingSharePreparationFailure(phase: .provider,
                    category: IncomingSharePreparationFailure.category(error), diagnostic: diagnostic) }
            }
        }
        var accepted = false
        defer { if !accepted { payload.discard() } }
        try currentContext()
        accepted = true
        return (context, payload, diagnostic)
    }
}

private final class IncomingShareLoad: Sendable {
    private struct State {
        var cancelled = false
        var progress: Progress?
        var continuation: CheckedContinuation<IncomingSharePayload, any Error>?
        var diagnostic = IncomingSharePreparationDiagnostic.Provider()
    }
    private let state = Mutex(State())
    var diagnostic: IncomingSharePreparationDiagnostic.Provider { state.withLock { $0.diagnostic } }
    func step(_ step: IncomingSharePreparationDiagnostic.Provider.Step) { state.withLock { $0.diagnostic.step = step } }
    func loading(_ loader: IncomingSharePreparationDiagnostic.Provider.Loader, type: String) {
        state.withLock {
            $0.diagnostic.step = .loading; $0.diagnostic.loader = loader
            $0.diagnostic.requestedType = IncomingSharePreparationDiagnostic.PublicType(rawValue: type).map(IncomingSharePreparationDiagnostic.OfferedType.known) ?? .other
        }
    }
    func received(_ item: Any?, error: (any Error)?) {
        state.withLock {
            $0.diagnostic.step = .received
            $0.diagnostic.value = .init(item)
            if let error { $0.diagnostic.failure = .init(error) }
        }
    }
    func failed(_ error: any Error) {
        state.withLock { if $0.diagnostic.failure == .none { $0.diagnostic.failure = .init(error) } }
    }
    func check() throws { if state.withLock({ $0.cancelled }) { throw CancellationError() } }
    func begin(_ continuation: CheckedContinuation<IncomingSharePayload, any Error>) {
        let cancelled = state.withLock { value in
            if value.cancelled { return true }; value.continuation = continuation; return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()) }
    }
    func progress(_ progress: Progress) {
        let cancelled = state.withLock { value in value.progress = progress; return value.cancelled }
        if cancelled { progress.cancel() }
    }
    func finish(_ result: Result<IncomingSharePayload, any Error>) {
        if case .failure(let error) = result { failed(error) }
        else { step(.complete) }
        let continuation = state.withLock { value in defer { value.continuation = nil }; return value.continuation }
        if let continuation { continuation.resume(with: result) }
        else if case .success(let payload) = result { payload.discard() }
    }
    func cancel() {
        let captured = state.withLock { value in
            value.cancelled = true
            defer { value.continuation = nil }
            return (value.progress, value.continuation)
        }
        captured.0?.cancel(); captured.1?.resume(throwing: CancellationError())
    }
}

private actor IncomingShareSweep {
    static let shared = IncomingShareSweep()
    func perform(_ parent: URL) throws { try IncomingShareFile.removeAbandoned(in: parent) }
}

enum IncomingShareIntake {
    @MainActor static func load(_ provider: NSItemProvider, parent: URL = FileManager.default.temporaryDirectory,
                               urlOnly: Bool = false, selected: (@MainActor (IncomingSharePreparationDiagnostic.Representation) -> Void)? = nil,
                               observed: (@MainActor (IncomingSharePreparationDiagnostic.Provider) -> Void)? = nil) async throws -> IncomingSharePayload {
        let load = IncomingShareLoad()
        defer { observed?(load.diagnostic) }
        load.step(.cleanup)
        do {
            try await IncomingShareSweep.shared.perform(parent)
            try Task.checkCancellation()
        } catch { load.failed(error); throw error }
        load.step(.selection)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                load.begin(continuation)
                do { try load.check() }
                catch { load.finish(.failure(error)); return }
                let identifiers = provider.registeredTypeIdentifiers
                if urlOnly && identifiers != [UTType.url.identifier] {
                    load.finish(.failure(IncomingShareError.unsupported)); return
                }
                let types = identifiers.compactMap(UTType.init)
                // Providers register
                // alternatives in fidelity order. A selected link must not
                // become a later HTML/archive/preview-file or file-URL representation.
                // An earlier document still owns the selection, including
                // its failure; never fall back from that document to a URL.
                // https://developer.apple.com/documentation/foundation/nsitemprovider/registeredcontenttypes
                let webURLIndex = types.firstIndex { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }
                let fileTypes = types.prefix(webURLIndex ?? types.endIndex)
                if let type = fileTypes.first(where: { $0.conforms(to: .image) }) ?? fileTypes.first(where: {
                    $0.conforms(to: .data) && !$0.conforms(to: .url) && ![.text, .plainText, .utf8PlainText].contains($0)
                }) {
                    selected?(type.conforms(to: .image) ? .imageFile : .dataFile)
                    load.loading(.file, type: type.identifier)
                    load.progress(provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { @Sendable url, error in
                        load.received(url, error: error)
                        load.finish(Result {
                            try load.check()
                            guard error == nil, let url else { throw IncomingShareError.unavailable }
                            load.step(.copying)
                            return try IncomingSharePayload.copy(url, mediaType: type.preferredMIMEType ?? "application/octet-stream", parent: parent, check: load.check)
                        })
                    })
                } else if fileTypes.contains(where: { $0.conforms(to: .fileURL) }) {
                    selected?(.scopedFileURL)
                    load.loading(.item, type: UTType.fileURL.identifier)
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { @Sendable item, error in
                        load.received(item, error: error)
                        load.finish(Result {
                            try load.check()
                            guard error == nil, let url = item as? URL, url.isFileURL else { throw IncomingShareError.unsupported }
                            load.step(.securityScope)
                            let scoped = url.startAccessingSecurityScopedResource()
                            guard scoped else { throw IncomingShareError.unsupported }
                            defer { url.stopAccessingSecurityScopedResource() }
                            load.step(.copying)
                            return try IncomingSharePayload.copy(url,
                                mediaType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                                parent: parent, check: load.check)
                        })
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    selected?(.webURL)
                    load.loading(.item, type: UTType.url.identifier)
                    // public.url can arrive as NSURL, NSString or NSData. Read
                    // that item once without requiring a provider-side class
                    // conversion; all three use the same bounded URL policy.
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier) { @Sendable item, error in
                        load.received(item, error: error)
                        load.finish(Result {
                            try load.check()
                            guard error == nil else { throw IncomingShareError.unavailable }
                            load.step(.validating)
                            if let url = item as? URL { return try IncomingSharePayload.webURL(url) }
                            if let text = item as? String {
                                guard text.utf8.count <= 8192 else { throw IncomingShareError.tooLarge }
                                load.step(.decodingURL)
                                return try IncomingSharePayload.webURLRepresentation(Data(text.utf8))
                            }
                            guard let bytes = item as? Data else { throw IncomingShareError.invalidInput }
                            load.step(.decodingURL)
                            return try IncomingSharePayload.webURLRepresentation(bytes)
                        })
                    }
                } else if let type = types.first(where: { $0.conforms(to: .plainText) || $0 == .text }) {
                    selected?(.text)
                    load.loading(.data, type: type.identifier)
                    load.progress(provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { @Sendable bytes, error in
                        load.received(bytes, error: error)
                        load.finish(Result {
                            try load.check()
                            if error == nil { load.step(.validating) }
                            guard error == nil, let bytes, bytes.count <= IncomingSharePayload.maximumTextBytes,
                                  let text = String(validating: bytes, as: UTF8.self) else { throw IncomingShareError.invalidInput }
                            return try IncomingSharePayload.plainText(text)
                        })
                    })
                } else { load.finish(.failure(IncomingShareError.unsupported)) }
            }
        } onCancel: { load.cancel() }
    }
}
