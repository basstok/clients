import CryptoKit
import Darwin
import Foundation
import ZIPFoundation

struct WhatsAppImportSelection: Sendable {
    let workspace: URL
    let zipURL: URL
    let displayName: String
    let textFiles: [String]
    let textFileCount: UInt64
    var uniqueTranscript: String? { textFileCount == 1 ? textFiles.first : nil }
    fileprivate let workspaceIdentity: [UInt64]
    fileprivate let workspaceMode: UInt64
    fileprivate let zipStamp: WhatsAppFileStamp
    fileprivate let zipSHA256: String
}


actor WhatsAppImportSourceWorker {
    private let checkCancellation: @Sendable () throws -> Void

    init(checkCancellation: @escaping @Sendable () throws -> Void = {}) {
        self.checkCancellation = checkCancellation
    }

    private func checkpoint() throws {
        try Task.checkCancellation()
        try checkCancellation()
    }

    private func checkedRoot(_ selection: WhatsAppImportSelection) throws -> WhatsAppDirectory {
        let root = try WhatsAppDirectory(selection.workspace)
        let stamp = try WhatsAppFileStamp(root.descriptor, regular: false)
        try whatsappRequire(Array(stamp.fields.prefix(2)) == selection.workspaceIdentity, "workspace_replaced")
        return root
    }

    private func validate(_ selection: WhatsAppImportSelection, cancellation: () throws -> Void) throws {
        try cancellation()
        let root = try checkedRoot(selection)
        try whatsappRequire(try WhatsAppFileStamp(root.descriptor, regular: false).fields[2] == selection.workspaceMode,
            "workspace_permissions_changed")
        let actual = try root.scan("input.zip", cancellation: cancellation)
        try whatsappRequire(actual.2 == selection.zipStamp && actual.1 == selection.zipSHA256, "staged_zip_changed")
        _ = try checkedRoot(selection)
    }

    private func selectedURL(_ url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
    }

    private func openSelectedFile(_ url: URL) throws -> FileHandle {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        try whatsappRequire(descriptor >= 0, "source_file_unavailable")
        do {
            let stamp = try WhatsAppFileStamp(descriptor, regular: false)
            try whatsappRequire(mode_t(stamp.fields[2]) & mode_t(S_IFMT) == mode_t(S_IFREG) && stamp.fields[3] > 0,
                "nonregular_selected_source")
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        } catch { close(descriptor); throw error }
    }

    private func copySelectedFile(_ url: URL, to target: FileHandle) throws -> (UInt64, String) {
        let source = try openSelectedFile(url)
        defer { try? source.close() }
        let before = try WhatsAppFileStamp(source.fileDescriptor, regular: false)
        var count: UInt64 = 0, digest = SHA256()
        while true {
            try checkpoint()
            guard let bytes = try source.read(upToCount: 65536), !bytes.isEmpty else { break }
            try whatsappRequire(UInt64(bytes.count) <= before.size - count, "source_grew_during_read")
            try target.write(contentsOf: bytes)
            count += UInt64(bytes.count)
            digest.update(data: bytes)
        }
        let after = try WhatsAppFileStamp(source.fileDescriptor, regular: false)
        try whatsappRequire(count == before.size && after == before,
            "source_changed_during_read")
        let current = try openSelectedFile(url)
        defer { try? current.close() }
        try whatsappRequire(try WhatsAppFileStamp(current.fileDescriptor, regular: false) == before, "source_path_replaced")
        return (count, digest.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func copyCoordinatedSelection(_ url: URL, to target: FileHandle) throws -> (UInt64, String) {
        let selected = selectedURL(url)
        var info = stat()
        try whatsappRequire(lstat(selected.path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            "nonregular_selected_source")
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<(UInt64, String), any Error>?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinated in
            result = Result {
                try checkpoint()
                let current = selectedURL(coordinated)
                try whatsappRequire(current == selected, "source_path_replaced")
                return try copySelectedFile(current, to: target)
            }
        }
        if coordinationError != nil { throw WhatsAppSourceError("source_coordination_failed") }
        guard let result else { throw WhatsAppSourceError("source_coordination_failed") }
        return try result.get()
    }

    func stage(url: URL, workspaceParent: URL) throws -> WhatsAppImportSelection {
        try checkpoint()
        let displayName = url.lastPathComponent
        try whatsappRequire(url.isFileURL && workspaceParent.isFileURL && !url.pathComponents.contains("..") &&
            !workspaceParent.pathComponents.contains("..") && WhatsAppSourceAdapter.safeName(displayName), "invalid_zip_source")
        let parent = try WhatsAppDirectory(workspaceParent.resolvingSymlinksInPath())
        let name = "whatsapp-import-" + UUID().uuidString.lowercased()
        try whatsappRequire(mkdirat(parent.descriptor, name, 0o700) == 0, "workspace_creation_failed")
        let root = try WhatsAppDirectory(parent: parent, name: name)
        let rootStamp = try WhatsAppFileStamp(root.descriptor, regular: false)
        let identity = Array(rootStamp.fields.prefix(2))
        var completed = false
        defer { if !completed { try? WhatsAppSourceAdapter.removeWorkspace(root.url, identity: identity) } }
        try checkpoint()
        let target = try root.create("input.zip")
        defer { try? target.close() }
        let original = try copyCoordinatedSelection(url, to: target)
        try target.close()
        let copy = try root.scan("input.zip", cancellation: checkpoint)
        try whatsappRequire(copy.0 == original.0 && copy.1 == original.1, "zip_copy_changed")
        let held = try root.read("input.zip")
        defer { try? held.close() }
        try whatsappRequire(try WhatsAppFileStamp(held.fileDescriptor) == copy.2, "zip_copy_replaced")
        let archive = try Archive(readingFileDescriptor: held.fileDescriptor)
        var textFiles: [String] = [], textFileCount: UInt64 = 0
        try archive.forEachStrictEntry(checkCancellation: checkpoint) { entry in
            try checkpoint()
            let name = entry.path
            try whatsappRequire(entry.type == .file && WhatsAppSourceAdapter.safeName(name), "zip_requires_flat_regular_files")
            if name.lowercased().hasSuffix(".txt") {
                textFileCount = try WhatsAppSourceAdapter.add(textFileCount, 1)
                if textFiles.count < 8 { textFiles.append(name) }
            }
        }
        try whatsappRequire(try WhatsAppFileStamp(held.fileDescriptor) == copy.2, "zip_changed_during_inspection")
        let selection = WhatsAppImportSelection(workspace: root.url, zipURL: root.url.appendingPathComponent("input.zip"),
            displayName: displayName, textFiles: textFiles, textFileCount: textFileCount, workspaceIdentity: identity,
            workspaceMode: rootStamp.fields[2], zipStamp: copy.2, zipSHA256: copy.1)
        try validate(selection, cancellation: checkpoint)
        _ = try checkedRoot(selection)
        try checkpoint()
        completed = true
        return selection
    }

    func prepare(_ selection: WhatsAppImportSelection, transcript: String, dialect: WhatsAppTranscriptDialect,
                 owner: MemberIdentity) throws -> WhatsAppPreparedSource {
        var prepared: WhatsAppPreparedSource?
        do {
            try validate(selection, cancellation: checkpoint)
            let source = try WhatsAppSourceAdapter.prepare(zipURL: selection.zipURL, transcript: transcript, dialect: dialect,
                owner: owner, workspaceParent: selection.workspace, checkCancellation: checkpoint)
            prepared = source
            try validate(selection, cancellation: checkpoint)
            try checkpoint()
            return source
        } catch {
            if let prepared { try? prepared.discard() }
            if !(error is CancellationError) {
                do { try validate(selection, cancellation: checkpoint) }
                catch is CancellationError {}
                catch { try? discard(selection) }
            }
            throw error
        }
    }

    func discard(_ selection: WhatsAppImportSelection) throws {
        _ = try checkedRoot(selection)
        try WhatsAppSourceAdapter.removeWorkspace(selection.workspace, identity: selection.workspaceIdentity)
    }

    func discardPrepared(_ source: WhatsAppPreparedSource) throws {
        try source.discard()
    }
}
