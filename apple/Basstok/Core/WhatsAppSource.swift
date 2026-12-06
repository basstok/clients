import CryptoKit
import Darwin
import Foundation

struct WhatsAppSourcePreview: Sendable {
    struct Sample: Sendable {
        let attribution: String
        let claimedLabel: String?
        let literalTime: String?
        let text: String
    }
    let files: UInt64
    let messages: UInt64
    let referencedMedia: UInt64
    let warnings: UInt64
    let samples: [Sample]
}

struct WhatsAppSourceOriginal: Sendable {
    let id: String
    let name: String
    let fileURL: URL
    let size: UInt64
    let sha256: String
    let offset: UInt64
}

struct WhatsAppSourceRecord: Sendable {
    let descriptor: Data
    let sourceFileIDs: [String]
}

struct WhatsAppPreparedSource: Sendable {
    let owner: MemberIdentity
    let directory: URL
    let declaration: ChatHistoryDeclaration
    let preview: WhatsAppSourcePreview
    let sourceSHA256: String
    fileprivate let workspace: URL
    fileprivate let identity: [UInt64]
    fileprivate let root: WhatsAppJSON

    func publicationNotes() throws -> String {
        let notes = WhatsAppJSON.object([("normalizer_contract_revision", root["backend_contract_revision"]),
            ("dialect", root["dialect"]), ("limitations", root["limitations"])]).data(sorted: true)
        try whatsappRequire(notes.count <= 4096, "history_source_notes_bound")
        guard let text = String(validating: notes, as: UTF8.self) else { throw WhatsAppSourceError("invalid_source_notes") }
        return text
    }

    private func checkedDirectory() throws -> WhatsAppDirectory {
        let selected = try WhatsAppDirectory(workspace)
        try whatsappRequire(Array(try WhatsAppFileStamp(selected.descriptor, regular: false).fields.prefix(2)) == identity, "workspace_replaced")
        return try WhatsAppDirectory(parent: selected, name: "source")
    }
    private func each(_ key: String, maximum: Int, cancellation: () throws -> Void,
                      consume: (WhatsAppJSON) throws -> Void) throws {
        let selected = try checkedDirectory()
        let expected = root[key]
        let handle = try selected.read(expected["path"].text)
        let reader = WhatsAppLines(handle, maximum: maximum)
        var digest = SHA256(), bytes: UInt64 = 0, records: UInt64 = 0
        while let line = try reader.next() {
            try cancellation()
            bytes = try WhatsAppSourceAdapter.add(bytes, UInt64(line.count))
            try whatsappRequire(bytes <= expected["bytes"].integer, "spool_grew")
            digest.update(data: line)
            try consume(JSONDecoder().decode(WhatsAppJSON.self, from: line))
            records = try WhatsAppSourceAdapter.add(records, 1)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        try whatsappRequire(bytes == expected["bytes"].integer && records == expected["records"].integer && actual == expected["sha256"].text, "spool_changed")
    }
    func forEachOriginal(checkCancellation: () throws -> Void = { try Task.checkCancellation() },
                         _ consume: (WhatsAppSourceOriginal) throws -> Void) throws {
        try each("files", maximum: 16384, cancellation: checkCancellation) { fact in
            let original = fact["original"]
            let name = try original["path"].text
            try whatsappRequire(WhatsAppSourceAdapter.safeName(name), "invalid_payload_path")
            try consume(WhatsAppSourceOriginal(id: fact["id"].text, name: fact["original_name"].text,
                fileURL: directory.appendingPathComponent(name), size: original["bytes"].integer,
                sha256: original["sha256"].text, offset: fact["original_offset"].integer))
        }
    }
    func forEachRecord(checkCancellation: () throws -> Void = { try Task.checkCancellation() },
                       _ consume: (WhatsAppSourceRecord) throws -> Void) throws {
        try each("records", maximum: 2 * 1024 * 1024, cancellation: checkCancellation) { record in
            var selected = Set<String>(), files: [String] = []
            for media in try record["media"].values {
                guard let id = media["file_id"].optionalText, !selected.contains(id) else { continue }
                let payload = try checkedDirectory().read("file-" + id + ".bin")
                defer { try? payload.close() }
                if try WhatsAppFileStamp(payload.fileDescriptor).size > 0 { selected.insert(id); files.append(id) }
            }
            try whatsappRequire(files.count <= 32, "history_message_attachment_bound")
            try consume(WhatsAppSourceRecord(descriptor: WhatsAppTranscript.descriptorBytes(record["descriptor"]), sourceFileIDs: files))
        }
    }
    func resolveOriginal(sourceFileID: String, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> WhatsAppSourceOriginal {
        try checkCancellation()
        try whatsappRequire(UUID(uuidString: sourceFileID)?.uuidString.lowercased() == sourceFileID, "invalid_source_file_id")
        let selected = try checkedDirectory()
        let work = try WhatsAppDirectory(parent: WhatsAppDirectory(workspace), name: "work")
        let file = try work.read("ref-" + sourceFileID + ".json")
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 4097) ?? Data()
        try whatsappRequire(bytes.count <= 4096, "normalized_reference_workspace_limit")
        let fact = try JSONDecoder().decode(WhatsAppJSON.self, from: bytes)
        let name = try fact["original_name"].text, original = fact["original"]
        let scope = WhatsAppJSON.object([("account_id", .string(owner.accountID)), ("owner_member_id", .string(owner.memberID))])
        try whatsappRequire(WhatsAppSourceAdapter.safeName(name) && fact["id"].text == sourceFileID &&
            WhatsAppSourceAdapter.fileID(scope: scope, namespace: declaration.sourceNamespace, name: name) == sourceFileID &&
            original["path"].text == "file-" + sourceFileID + ".bin", "source_reference_mismatch")
        let measured = try selected.scan(original["path"].text, cancellation: checkCancellation)
        let offset = try fact["original_offset"].integer
        try whatsappRequire(measured.0 == original["bytes"].integer && measured.1 == original["sha256"].text &&
            offset <= declaration.originalSize && measured.0 <= declaration.originalSize - offset, "source_payload_changed")
        return WhatsAppSourceOriginal(id: sourceFileID, name: name, fileURL: directory.appendingPathComponent(try original["path"].text),
            size: measured.0, sha256: measured.1, offset: offset)
    }
    func forEachCatalogEntry(checkCancellation: () throws -> Void = { try Task.checkCancellation() },
                             _ consume: (Data) throws -> Void) throws {
        try each("catalog", maximum: 16384, cancellation: checkCancellation) { try consume($0.data(sorted: true)) }
    }
    func verifyUnchanged(checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws {
        let selected = try checkedDirectory()
        let rootFact = try selected.scan("source.json", cancellation: checkCancellation)
        try whatsappRequire(rootFact.1 == sourceSHA256, "source_root_changed")
        var whole = SHA256(), size: UInt64 = 0
        try forEachOriginal(checkCancellation: checkCancellation) { fact in
            let actual = try selected.scan(fact.fileURL.lastPathComponent, cancellation: checkCancellation) { whole.update(data: $0) }
            try whatsappRequire(actual.0 == fact.size && actual.1 == fact.sha256 && fact.offset == size, "original_changed")
            size = try WhatsAppSourceAdapter.add(size, actual.0)
        }
        try whatsappRequire(size == declaration.originalSize && whole.finalize().map { String(format: "%02x", $0) }.joined() == declaration.originalSHA256, "original_concatenation_changed")
        for key in ["records", "report", "catalog"] {
            try each(key, maximum: key == "records" ? 2 * 1024 * 1024 : 16384, cancellation: checkCancellation) { _ in }
        }
    }
    func discard() throws { try WhatsAppSourceAdapter.removeWorkspace(workspace, identity: identity) }
}


enum WhatsAppSourceAdapter {
    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".." && !name.utf8.contains(47) && !name.utf8.contains(92) &&
            name.range(of: "^[A-Za-z]:", options: .regularExpression) == nil && !name.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
    static func add(_ first: UInt64, _ second: UInt64) throws -> UInt64 {
        let (result, overflow) = first.addingReportingOverflow(second)
        try whatsappRequire(!overflow, "source_integer_overflow")
        return result
    }
    static func opaqueID(scope: WhatsAppJSON, namespace: String, kind: String, value: WhatsAppJSON) -> String {
        let material = WhatsAppJSON.array([.string("whatsapp-offline-v1"), scope, .string(namespace), .string(kind), value]).data(sorted: true)
        var bytes = Array(SHA256.hash(data: material).prefix(16))
        bytes[6] = bytes[6] & 15 | 64; bytes[8] = bytes[8] & 63 | 128
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return [String(hex.prefix(8)), String(hex.dropFirst(8).prefix(4)), String(hex.dropFirst(12).prefix(4)),
            String(hex.dropFirst(16).prefix(4)), String(hex.dropFirst(20))].joined(separator: "-")
    }
    static func fileID(scope: WhatsAppJSON, namespace: String, name: String) -> String {
        opaqueID(scope: scope, namespace: namespace, kind: "file", value: .string(name))
    }
    static func portableKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func reference(_ name: String, count: UInt64, directory: WhatsAppDirectory, cancellation: () throws -> Void) throws -> WhatsAppJSON {
        let measured = try directory.scan(name, cancellation: cancellation)
        return .object([("path", .string(name)), ("bytes", .number(measured.0)), ("sha256", .string(measured.1)), ("records", .number(count))])
    }
    private static func previewText(_ text: String) -> String {
        var result = "", size = 0
        for scalar in text.unicodeScalars {
            let literal = String(scalar)
            if literal.utf8.count > 512 - size { break }
            result += literal; size += literal.utf8.count
        }
        return result
    }

    static func normalize(extractedDirectory: URL, transcript: String, dialect: WhatsAppTranscriptDialect, owner: MemberIdentity,
                          workspaceParent: URL, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> WhatsAppPreparedSource {
        try normalizeFiles(extractedDirectory: extractedDirectory, originalNames: nil, transcript: transcript, dialect: dialect,
            owner: owner, workspaceParent: workspaceParent, checkCancellation: checkCancellation)
    }

    static func normalizeFiles(extractedDirectory: URL, originalNames: FileHandle?, transcript: String, dialect: WhatsAppTranscriptDialect,
                               owner: MemberIdentity, workspaceParent: URL, checkCancellation: () throws -> Void) throws -> WhatsAppPreparedSource {
        try whatsappRequire(safeName(transcript) && [owner.accountID, owner.memberID].allSatisfy {
            $0.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
        }, "explicit_transcript_and_qualified_owner_required")
        let parent = try WhatsAppDirectory(workspaceParent), source = try WhatsAppDirectory(extractedDirectory)
        let rootName = "whatsapp-" + UUID().uuidString.lowercased()
        try whatsappRequire(mkdirat(parent.descriptor, rootName, 0o700) == 0, "workspace_creation_failed")
        let workspace = workspaceParent.appendingPathComponent(rootName, isDirectory: true)
        let rootDirectory = try WhatsAppDirectory(parent: parent, name: rootName)
        let identity = Array(try WhatsAppFileStamp(rootDirectory.descriptor, regular: false).fields.prefix(2))
        var completed = false
        defer { if !completed { try? removeWorkspace(workspace, identity: identity) } }
        try whatsappRequire(mkdirat(rootDirectory.descriptor, "work", 0o700) == 0 && mkdirat(rootDirectory.descriptor, "source", 0o700) == 0, "workspace_creation_failed")
        let work = try WhatsAppDirectory(parent: rootDirectory, name: "work")
        let destination = try WhatsAppDirectory(parent: rootDirectory, name: "source")
        let sourceStamp = try WhatsAppFileStamp(source.descriptor, regular: false)
        let initial = try work.create("initial.jsonl")
        func collect(_ name: String, storedAs physical: String, expected: [WhatsAppJSON]? = nil) throws {
            try checkCancellation()
            try whatsappRequire(safeName(name), "unsafe_source_filename")
            let fact = try source.scan(physical, cancellation: checkCancellation)
            if let expected {
                try whatsappRequire(fact.0 == expected[2].integer && fact.1 == expected[3].text &&
                    fact.2.fields == expected[4].values.map { try $0.integer }, "extracted_zip_file_changed")
            }
            let row = WhatsAppJSON.array([.string(portableKey(name)), .string(name), .number(fact.0), .string(fact.1),
                .array(fact.2.fields.map(WhatsAppJSON.number)), .string(physical)])
            try initial.write(contentsOf: row.data(sorted: true) + Data([10]))
        }
        if let originalNames {
            let names = WhatsAppLines(originalNames, maximum: 16384)
            var count: UInt64 = 0, actual: UInt64 = 0
            while let line = try names.next() {
                let row = try JSONDecoder().decode(WhatsAppJSON.self, from: line).values
                try whatsappRequire(row.count == 5, "invalid_zip_name_index")
                try collect(row[0].text, storedAs: row[1].text, expected: row)
                count = try add(count, 1)
            }
            try source.eachName { _ in actual = try add(actual, 1) }
            try whatsappRequire(actual == count, "zip_file_inventory_changed")
        } else {
            try source.eachName { name in try collect(name, storedAs: name) }
        }
        try initial.close()
        let literal = try work.create("literal.jsonl")
        var previous: String?
        try WhatsAppSpoolSort.sorted("initial.jsonl", in: work, prefix: "portable", cancellation: checkCancellation) { row in
            let values = try row.values, key = try values[0].text
            try whatsappRequire(previous?.utf8.elementsEqual(key.utf8) != true, "duplicate_portable_source_filename")
            previous = key
            let reordered = WhatsAppJSON.array([values[1], values[1], values[2], values[3], values[4], values[5]])
            try literal.write(contentsOf: reordered.data(sorted: true) + Data([10]))
        }
        try literal.close()
        let inventoryFile = try work.create("inventory.jsonl")
        var inventory = SHA256(), files: UInt64 = 0, foundTranscript = false
        try WhatsAppSpoolSort.sorted("literal.jsonl", in: work, prefix: "literal", cancellation: checkCancellation) { row in
            let values = try row.values, name = try values[0].text
            let named = WhatsAppJSON.object([("name", .string(name)), ("bytes", values[2]), ("sha256", values[3])]).data(sorted: true) + Data([10])
            inventory.update(data: named); try inventoryFile.write(contentsOf: row.data(sorted: true) + Data([10]))
            files = try add(files, 1)
            if name.utf8.elementsEqual(transcript.utf8) { foundTranscript = true }
        }
        try inventoryFile.close()
        try whatsappRequire(foundTranscript && (try WhatsAppFileStamp(source.descriptor, regular: false)) == sourceStamp, "selected_transcript_missing_or_source_changed")
        let inventorySHA256 = inventory.finalize().map { String(format: "%02x", $0) }.joined()
        let namespace = WhatsAppJSON.digest(WhatsAppJSON.array([.string("whatsapp-offline-v1"), .string(dialect.rawValue), .string(transcript), .string(inventorySHA256)]).data(sorted: true))
        let scope = WhatsAppJSON.object([("account_id", .string(owner.accountID)), ("owner_member_id", .string(owner.memberID))])
        let transcriptID = fileID(scope: scope, namespace: namespace, name: transcript)
        let filesOutput = try destination.create("files.jsonl"), catalog = try destination.create("catalog.jsonl")
        let inventoryRows = WhatsAppLines(try work.read("inventory.jsonl"), maximum: 16384)
        var originalSize: UInt64 = 0
        while let bytes = try inventoryRows.next() {
            try checkCancellation()
            let row = try JSONDecoder().decode(WhatsAppJSON.self, from: bytes).values
            let name = try row[0].text, id = fileID(scope: scope, namespace: namespace, name: name), payload = "file-" + id + ".bin"
            let target = try destination.create(payload)
            let fact = try source.scan(row[5].text, cancellation: checkCancellation) { try target.write(contentsOf: $0) }
            try target.close()
            try whatsappRequire(fact.0 == row[2].integer && fact.1 == row[3].text && fact.2.fields == row[4].values.map { try $0.integer }, "source_changed_between_validation_and_copy")
            let reference = WhatsAppJSON.object([("id", .string(id)), ("original_name", .string(name)), ("original_offset", .number(originalSize)),
                ("role", .string(name.utf8.elementsEqual(transcript.utf8) ? "transcript" : "supplied_file")),
                ("original", .object([("path", .string(payload)), ("bytes", .number(fact.0)), ("sha256", .string(fact.1))])),
                ("media_type", .string("application/octet-stream"))])
            originalSize = try add(originalSize, fact.0)
            try filesOutput.write(contentsOf: reference.data(sorted: true) + Data([10]))
            try work.write("ref-" + id + ".json", reference.data(sorted: true))
            try catalog.write(contentsOf: WhatsAppJSON.object([("source_record_id", .string(id)), ("code", .string("original_file")),
                ("detail", .string(String(decoding: reference.data(sorted: true), as: UTF8.self)))]).data(sorted: true) + Data([10]))
        }
        try filesOutput.close()
        let records = try destination.create("records.jsonl"), report = try destination.create("report.jsonl")
        var count: UInt64 = 0, issues: UInt64 = 0, catalogEntries = files, referencedMedia: UInt64 = 0
        var plan = String(repeating: "0", count: 64), samples: [WhatsAppSourcePreview.Sample] = []
        func lookup(_ id: String) throws -> WhatsAppJSON? {
            try whatsappRequire(UUID(uuidString: id) != nil, "invalid_source_file_id")
            let name = "ref-" + id + ".json"
            var info = stat()
            if fstatat(work.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                try whatsappRequire(errno == ENOENT, "source_reference_unavailable"); return nil
            }
            let file = try work.read(name); defer { try? file.close() }
            let bytes = try file.read(upToCount: 4097) ?? Data()
            try whatsappRequire(bytes.count <= 4096, "normalized_reference_workspace_limit")
            return try JSONDecoder().decode(WhatsAppJSON.self, from: bytes)
        }
        func entry(id: String, code: String, detail: String) throws {
            try catalog.write(contentsOf: WhatsAppJSON.object([("source_record_id", .string(id)), ("code", .string(code)), ("detail", .string(detail))]).data(sorted: true) + Data([10]))
            catalogEntries = try add(catalogEntries, 1)
        }
        try WhatsAppTranscript.records(in: destination, name: "file-" + transcriptID + ".bin", dialect: dialect, cancellation: checkCancellation) { raw in
            try checkCancellation()
            let (item, references) = try WhatsAppTranscript.normalize(raw, transcriptID: transcriptID, scope: scope, namespace: namespace, lookup: lookup)
            plan = WhatsAppJSON.chain(plan, try WhatsAppTranscript.descriptorBytes(item["descriptor"]))
            try records.write(contentsOf: item.data() + Data([10])); count = try add(count, 1)
            let id = try item["id"].text
            try entry(id: id, code: "record_byte_spans", detail: String(decoding: WhatsAppJSON.object([("source", item["source_span"]), ("body", item["body_span"])]).data(sorted: true), as: UTF8.self))
            for media in try item["media"].values {
                try entry(id: id, code: "media_reference", detail: String(decoding: WhatsAppJSON.object([("body_offset_bytes", media["body_offset_bytes"]),
                    ("body_length_bytes", media["body_length_bytes"]), ("file_id", media["file_id"]), ("status", media["status"])]).data(sorted: true), as: UTF8.self))
            }
            for warning in try item["warnings"].values {
                let code = try warning.text
                try report.write(contentsOf: WhatsAppJSON.object([("record_ordinal", .number(raw.ordinal)), ("code", .string(code))]).data(sorted: true) + Data([10]))
                try entry(id: id, code: code, detail: "Literal source retained; no identity, complete-history or absolute-time inference.")
                issues = try add(issues, 1)
            }
            for reference in references {
                let marker = "used-" + (try reference["id"].text)
                let file = openat(work.descriptor, marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if file >= 0 { close(file); referencedMedia = try add(referencedMedia, 1) }
                else { try whatsappRequire(errno == EEXIST, "media_inventory_failed") }
            }
            if samples.count < 6 {
                let author = item["descriptor"]["authorship"]
                samples.append(.init(attribution: try author["type"].text, claimedLabel: author["label"].optionalText,
                    literalTime: author["source"]["source_time"].optionalText, text: previewText(try item["body_text"].text)))
            }
        }
        try records.close(); try report.close(); try catalog.close()
        var whole = SHA256(), verifiedSize: UInt64 = 0
        let copied = WhatsAppLines(try destination.read("files.jsonl"), maximum: 16384)
        while let bytes = try copied.next() {
            let original = try JSONDecoder().decode(WhatsAppJSON.self, from: bytes)["original"]
            let fact = try destination.scan(original["path"].text, cancellation: checkCancellation) { whole.update(data: $0) }
            try whatsappRequire(fact.0 == original["bytes"].integer && fact.1 == original["sha256"].text, "copied_original_changed")
            verifiedSize = try add(verifiedSize, fact.0)
        }
        try whatsappRequire(verifiedSize == originalSize && (try WhatsAppFileStamp(source.descriptor, regular: false)) == sourceStamp, "source_changed_before_publication")
        let finalInventory = WhatsAppLines(try work.read("inventory.jsonl"), maximum: 16384)
        while let bytes = try finalInventory.next() {
            try checkCancellation()
            let row = try JSONDecoder().decode(WhatsAppJSON.self, from: bytes).values
            let file = try source.read(row[5].text); defer { try? file.close() }
            try whatsappRequire(WhatsAppFileStamp(file.fileDescriptor).fields == row[4].values.map { try $0.integer }, "source_changed_before_publication")
        }
        let declarationJSON = WhatsAppJSON.object([("source_namespace", .string(namespace)), ("source_system", .string("whatsapp_text_export")),
            ("messages", .number(count)), ("original_size", .number(originalSize)),
            ("original_sha256", .string(whole.finalize().map { String(format: "%02x", $0) }.joined())), ("plan_sha256", .string(plan))])
        let declaration = try JSONDecoder().decode(ChatHistoryDeclaration.self, from: declarationJSON.data())
        let limitations = ["external_intermediate_not_an_admission_contract", "claims_not_authenticated_people_or_system_authority",
            "syntactic_message_and_speaker_boundaries_can_be_ambiguous", "absolute_times_not_inferred",
            "all_supplied_files_retained_even_without_recognized_reference", "plain_text_escaped_to_literal_commonmark",
            "only_explicit_english_media_markers_link_files", "filename_suffix_is_not_media_validation",
            "export_completeness_and_backup_restoration_not_guaranteed", "no_live_transport_or_canonical_publication"]
        let root = WhatsAppJSON.object([("format_version", .number(1)), ("backend_contract_revision", .string("fa2fc9bf166d70621b722376b4fb5c1bc0d56bde")),
            ("qualified_scope", scope), ("descriptor_encoding", .string("compact_utf8_field_order_recursive_explicit_null_optionals")),
            ("declaration", declarationJSON), ("dialect", .string(dialect.rawValue)), ("transcript_file_id", .string(transcriptID)),
            ("original_order", .string("literal_filename_utf8_bytes")), ("filename_integrity", .string("named_inventory_namespace_and_private_catalog_not_concatenation_hash")),
            ("files", try reference("files.jsonl", count: files, directory: destination, cancellation: checkCancellation)),
            ("records", try reference("records.jsonl", count: count, directory: destination, cancellation: checkCancellation)),
            ("report", try reference("report.jsonl", count: issues, directory: destination, cancellation: checkCancellation)),
            ("catalog", try reference("catalog.jsonl", count: catalogEntries, directory: destination, cancellation: checkCancellation)),
            ("limitations", .array(limitations.map(WhatsAppJSON.string)))])
        let rootBytes = root.data(sorted: true) + Data([10])
        try destination.write("source.tmp", rootBytes)
        try checkCancellation()
        let selected = try WhatsAppDirectory(workspace)
        try whatsappRequire(Array(try WhatsAppFileStamp(selected.descriptor, regular: false).fields.prefix(2)) == identity, "workspace_replaced")
        try whatsappRequire(renameat(destination.descriptor, "source.tmp", destination.descriptor, "source.json") == 0, "source_publication_failed")
        completed = true
        return WhatsAppPreparedSource(owner: owner, directory: destination.url, declaration: declaration,
            preview: .init(files: files, messages: count, referencedMedia: referencedMedia, warnings: issues, samples: samples),
            sourceSHA256: WhatsAppJSON.digest(rootBytes), workspace: workspace, identity: identity, root: root)
    }

    static func removeWorkspace(_ url: URL, identity: [UInt64]) throws {
        let parent = try WhatsAppDirectory(url.deletingLastPathComponent()), selected = try WhatsAppDirectory(url)
        try whatsappRequire(Array(try WhatsAppFileStamp(selected.descriptor, regular: false).fields.prefix(2)) == identity, "workspace_replaced")
        func clear(_ directory: WhatsAppDirectory) throws {
            try directory.eachName { name in
                var info = stat()
                try whatsappRequire(fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0, "workspace_cleanup_failed")
                if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                    try clear(WhatsAppDirectory(parent: directory, name: name))
                    try whatsappRequire(unlinkat(directory.descriptor, name, AT_REMOVEDIR) == 0, "workspace_cleanup_failed")
                } else { try whatsappRequire(unlinkat(directory.descriptor, name, 0) == 0, "workspace_cleanup_failed") }
            }
        }
        try clear(selected)
        let current = try WhatsAppDirectory(url)
        try whatsappRequire(Array(try WhatsAppFileStamp(current.descriptor, regular: false).fields.prefix(2)) == identity, "workspace_replaced")
        try whatsappRequire(unlinkat(parent.descriptor, url.lastPathComponent, AT_REMOVEDIR) == 0, "workspace_cleanup_failed")
    }
}
