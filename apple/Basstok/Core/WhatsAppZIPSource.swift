import CryptoKit
import Darwin
import Foundation
import ZIPFoundation

extension WhatsAppSourceAdapter {
    static func prepare(zipURL: URL, transcript: String, dialect: WhatsAppTranscriptDialect, owner: MemberIdentity,
                        workspaceParent: URL, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> WhatsAppPreparedSource {
        try checkCancellation()
        try whatsappRequire(zipURL.isFileURL && safeName(zipURL.lastPathComponent), "invalid_zip_source")
        let input = try WhatsAppDirectory(zipURL.deletingLastPathComponent())
        let parent = try WhatsAppDirectory(workspaceParent)
        let name = "whatsapp-zip-" + UUID().uuidString.lowercased()
        try whatsappRequire(mkdirat(parent.descriptor, name, 0o700) == 0, "workspace_creation_failed")
        let workspace = workspaceParent.appendingPathComponent(name, isDirectory: true)
        let root = try WhatsAppDirectory(parent: parent, name: name)
        let identity = Array(try WhatsAppFileStamp(root.descriptor, regular: false).fields.prefix(2))
        defer { try? removeWorkspace(workspace, identity: identity) }
        try whatsappRequire(mkdirat(root.descriptor, "files", 0o700) == 0, "workspace_creation_failed")
        let files = try WhatsAppDirectory(parent: root, name: "files")
        let filesIdentity = Array(try WhatsAppFileStamp(files.descriptor, regular: false).fields.prefix(2))
        let staged = try root.create("input.zip")
        let original = try input.scan(zipURL.lastPathComponent, cancellation: checkCancellation) { try staged.write(contentsOf: $0) }
        try staged.close()
        let copied = try root.scan("input.zip", cancellation: checkCancellation)
        try whatsappRequire(copied.0 == original.0 && copied.1 == original.1, "zip_copy_changed")
        let held = try root.read("input.zip")
        defer { try? held.close() }
        try whatsappRequire(try WhatsAppFileStamp(held.fileDescriptor) == copied.2, "zip_copy_replaced")
        let archive = try Archive(readingFileDescriptor: held.fileDescriptor)
        let names = try root.create("names.jsonl")
        var count: UInt64 = 0
        try archive.forEachStrictEntry(checkCancellation: checkCancellation) { entry in
            try checkCancellation()
            let originalName = entry.path
            try whatsappRequire(entry.type == .file && safeName(originalName), "zip_requires_flat_regular_files")
            try whatsappRequire(entry.uncompressedSize <= 64 * 1024 * 1024 * 1024, "source_asset_bound")
            let physical = "entry-" + String(count) + ".bin"
            let output = try files.create(physical)
            defer { try? output.close() }
            var written: UInt64 = 0
            var digest = SHA256()
            let checksum = try archive.extract(entry, bufferSize: 65536, skipCRC32: false) { chunk in
                try checkCancellation()
                try whatsappRequire(UInt64(chunk.count) <= entry.uncompressedSize - written, "zip_expanded_size_mismatch")
                try output.write(contentsOf: chunk)
                digest.update(data: chunk)
                written += UInt64(chunk.count)
            }
            try whatsappRequire(written == entry.uncompressedSize && checksum == entry.checksum, "zip_crc_or_size_mismatch")
            let stamp = try WhatsAppFileStamp(output.fileDescriptor)
            try whatsappRequire(stamp.size == written, "zip_output_size_mismatch")
            try output.close()
            let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
            try names.write(contentsOf: WhatsAppJSON.array([.string(originalName), .string(physical), .number(written),
                .string(hash), .array(stamp.fields.map(WhatsAppJSON.number))]).data() + Data([10]))
            count = try add(count, 1)
        }
        try names.close()
        try whatsappRequire(count > 0, "empty_zip_source")
        try whatsappRequire(try WhatsAppFileStamp(held.fileDescriptor) == copied.2, "zip_changed_during_extraction")
        let namesFact = try root.scan("names.jsonl", cancellation: checkCancellation)
        let prepared = try normalizeFiles(extractedDirectory: files.url, originalNames: root.read("names.jsonl"),
            transcript: transcript, dialect: dialect, owner: owner, workspaceParent: workspaceParent, checkCancellation: checkCancellation)
        do {
            let finalCopy = try root.scan("input.zip", cancellation: checkCancellation)
            let finalInput = try input.scan(zipURL.lastPathComponent, cancellation: checkCancellation)
            let finalNames = try root.scan("names.jsonl", cancellation: checkCancellation)
            let currentFiles = try WhatsAppDirectory(parent: root, name: "files")
            try whatsappRequire(finalCopy.0 == copied.0 && finalCopy.1 == copied.1 && finalCopy.2 == copied.2 &&
                finalInput.0 == original.0 && finalInput.1 == original.1 && finalInput.2 == original.2, "zip_changed_before_publication")
            try whatsappRequire(finalNames.0 == namesFact.0 && finalNames.1 == namesFact.1 && finalNames.2 == namesFact.2 &&
                Array(try WhatsAppFileStamp(currentFiles.descriptor, regular: false).fields.prefix(2)) == filesIdentity, "zip_index_or_directory_changed")
            let current = try WhatsAppDirectory(workspace)
            try whatsappRequire(Array(try WhatsAppFileStamp(current.descriptor, regular: false).fields.prefix(2)) == identity, "workspace_replaced")
            try prepared.verifyUnchanged(checkCancellation: checkCancellation)
            return prepared
        } catch {
            try? prepared.discard()
            throw error
        }
    }
}
