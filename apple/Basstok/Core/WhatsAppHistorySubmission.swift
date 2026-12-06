import Darwin
import Foundation


enum WhatsAppHistorySubmission {
    private struct Pages {
        let directory: WhatsAppDirectory
        let prefix: String
        let maximum: Int
        private(set) var count: UInt64 = 0
        private(set) var position: UInt64 = 0
        private var first: UInt64 = 0
        private var pending: [WhatsAppJSON] = []
        private var bytes = 0

        init(directory: WhatsAppDirectory, prefix: String, maximum: Int) {
            self.directory = directory; self.prefix = prefix; self.maximum = maximum
        }
        mutating func append(_ value: WhatsAppJSON, advance: UInt64 = 1) throws {
            let size = value.data().count + 1
            try whatsappRequire(size <= maximum - 1024, "history_source_unit_bound")
            if pending.count == 32 || size > maximum - 1024 - bytes { try flush() }
            pending.append(value); bytes += size
            position = try WhatsAppSourceAdapter.add(position, advance)
        }
        mutating func flush() throws {
            guard !pending.isEmpty else { return }
            try directory.write(prefix + "-" + String(count) + ".json",
                WhatsAppJSON.object([("first", .number(first)), ("values", .array(pending))]).data())
            count = try WhatsAppSourceAdapter.add(count, 1)
            first = position; pending = []; bytes = 0
        }
    }

    static func submit(_ source: WhatsAppPreparedSource, using connection: BasstokAPI,
                       workspaceParent: URL,
                       checkAuthorization: @Sendable () async throws -> Void) async throws -> Chat {
        try Task.checkCancellation()
        try await checkAuthorization()
        let api = try await connection.capturedSession()
        try source.verifyUnchanged()
        let parent = try WhatsAppDirectory(workspaceParent)
        let name = "whatsapp-upload-" + UUID().uuidString.lowercased()
        try whatsappRequire(mkdirat(parent.descriptor, name, 0o700) == 0, "workspace_creation_failed")
        let url = workspaceParent.appendingPathComponent(name, isDirectory: true)
        let work = try WhatsAppDirectory(parent: parent, name: name)
        let identity = Array(try WhatsAppFileStamp(work.descriptor, regular: false).fields.prefix(2))
        defer { try? WhatsAppSourceAdapter.removeWorkspace(url, identity: identity) }

        let inventory = try work.create("originals.jsonl")
        defer { try? inventory.close() }
        try source.forEachOriginal { original in
            try inventory.write(contentsOf: WhatsAppJSON.array([.string(original.id), .number(original.size),
                .string(original.sha256), .number(original.offset)]).data() + Data([10]))
        }
        try inventory.close()
        var records = Pages(directory: work, prefix: "records", maximum: 4 * 1024 * 1024)
        var chain = String(repeating: "0", count: 64)
        try source.forEachRecord { record in
            let descriptor = try JSONDecoder().decode(WhatsAppJSON.self, from: record.descriptor)
            try whatsappRequire(descriptor["assets"].values.count == record.sourceFileIDs.count, "history_attachment_mapping_mismatch")
            chain = WhatsAppJSON.chain(chain, record.descriptor)
            try records.append(.object([("descriptor", descriptor), ("files", .array(record.sourceFileIDs.map(WhatsAppJSON.string)))]))
        }
        try records.flush()
        try whatsappRequire(records.position == source.declaration.messages && chain == source.declaration.planSHA256,
            "history_descriptor_chain_mismatch")
        var catalog = Pages(directory: work, prefix: "catalog", maximum: 256 * 1024)
        try source.forEachCatalogEntry { bytes in try catalog.append(JSONDecoder().decode(WhatsAppJSON.self, from: bytes)) }
        try catalog.flush()
        try source.verifyUnchanged()
        try await checkAuthorization()
        let selection = try await api.preparePrivateChatHistory(source.declaration, owner: source.owner)
        try await checkAuthorization()
        if case let .published(chat) = selection {
            try source.verifyUnchanged()
            try Task.checkCancellation()
            try await checkAuthorization()
            return chat
        }
        guard case let .prepared(preparation) = selection else { throw BasstokTransportError.invalidResponse }

        func check() async throws {
            try Task.checkCancellation()
            try await checkAuthorization()
            let current = try WhatsAppDirectory(url)
            try whatsappRequire(Array(try WhatsAppFileStamp(current.descriptor, regular: false).fields.prefix(2)) == identity,
                "workspace_replaced")
        }
        func upload(_ file: URL, name: String, mediaType: String, size: UInt64, sha256: String) async throws -> WhatsAppJSON {
            try await check()
            let asset = try await api.uploadFileAsset(id: UUID().uuidString.lowercased(), name: name, mediaType: mediaType,
                fileURL: file, chatID: preparation.locator, attachToParent: false,
                expected: AssetFileExpectation(size: size, sha256: sha256))
            try await check()
            return .object([("id", .string(asset.id)), ("sha256", .string(asset.sha256))])
        }
        func uploadJSON(_ value: WhatsAppJSON, name: String, maximum: Int) async throws -> WhatsAppJSON {
            let data = value.data()
            try whatsappRequire(!data.isEmpty && data.count <= maximum, "history_source_unit_bound")
            try work.write(name, data)
            return try await upload(url.appendingPathComponent(name), name: name, mediaType: "application/json",
                size: UInt64(data.count), sha256: WhatsAppJSON.digest(data))
        }
        var originals = Pages(directory: work, prefix: "original", maximum: 16384)
        let rows = WhatsAppLines(try work.read("originals.jsonl"), maximum: 4096)
        var originalSize: UInt64 = 0
        while let bytes = try rows.next() {
            try await check()
            let row = try JSONDecoder().decode(WhatsAppJSON.self, from: bytes).values
            try whatsappRequire(row.count == 4, "invalid_original_spool")
            let original = try source.resolveOriginal(sourceFileID: row[0].text)
            try whatsappRequire(original.size == row[1].integer && original.sha256 == row[2].text &&
                original.offset == row[3].integer && original.offset == originalSize, "original_inventory_changed")
            originalSize = try WhatsAppSourceAdapter.add(originalSize, original.size)
            if original.size == 0 { continue }
            let reference = try await upload(original.fileURL, name: original.name, mediaType: "application/octet-stream",
                size: original.size, sha256: original.sha256)
            try work.write("uploaded-" + original.id + ".json", WhatsAppJSON.object([
                ("reference", reference), ("descriptor", .object([("name", .string(original.name)),
                    ("media_type", .string("application/octet-stream")), ("size", .number(original.size)),
                    ("sha256", .string(original.sha256))]))]).data())
            try originals.append(.object([("asset", reference), ("size", .number(original.size))]), advance: original.size)
        }
        try originals.flush()
        try whatsappRequire(originalSize == source.declaration.originalSize && originals.position == originalSize,
            "original_inventory_coverage_mismatch")

        func read(_ name: String, maximum: Int) throws -> WhatsAppJSON {
            let file = try work.read(name)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: maximum + 1) ?? Data()
            try whatsappRequire(bytes.count <= maximum, "history_source_unit_bound")
            return try JSONDecoder().decode(WhatsAppJSON.self, from: bytes)
        }
        func pages(_ pages: Pages, field: String, maximum: Int, messages: Bool = false) async throws -> WhatsAppJSON? {
            var next: WhatsAppJSON?
            var remaining = pages.count
            while remaining > 0 {
                try await check()
                remaining -= 1
                let saved = try read(pages.prefix + "-" + String(remaining) + ".json", maximum: maximum)
                let values = try saved["values"].values.map { value -> WhatsAppJSON in
                    guard messages else { return value }
                    let descriptor = value["descriptor"]
                    let files = try value["files"].values, descriptors = try descriptor["assets"].values
                    try whatsappRequire(files.count == descriptors.count && files.count <= 32, "history_attachment_mapping_mismatch")
                    var assets: [WhatsAppJSON] = []
                    for (file, expected) in zip(files, descriptors) {
                        let id = try file.text
                        try whatsappRequire(UUID(uuidString: id)?.uuidString.lowercased() == id, "invalid_source_file_id")
                        let cached = try read("uploaded-" + id + ".json", maximum: 4096)
                        try whatsappRequire(cached["descriptor"].data(sorted: true) == expected.data(sorted: true),
                            "uploaded_attachment_mismatch")
                        assets.append(cached["reference"])
                    }
                    return .object([("body", descriptor["body"]), ("authorship", descriptor["authorship"]),
                        ("created_at", descriptor["created_at"]), ("assets", .array(assets))])
                }
                var fields: [(String, WhatsAppJSON)] = [("format_version", .number(1)),
                    (field == "parts" ? "offset" : "first", saved["first"]), (field, .array(values))]
                if let next { fields.append(("next", next)) }
                next = try await uploadJSON(.object(fields), name: pages.prefix + "-wire-" + String(remaining) + ".json", maximum: maximum)
            }
            return next
        }
        let first = try await pages(records, field: "messages", maximum: 4 * 1024 * 1024, messages: true)
        let original = try await pages(originals, field: "parts", maximum: 16384)
        let evidence = try await pages(catalog, field: "entries", maximum: 256 * 1024)
        guard let first, let original else { throw WhatsAppSourceError("empty_history_source") }
        var fields: [(String, WhatsAppJSON)] = [("format_version", .number(1)), ("first", first), ("original", original),
            ("notes", .string(try source.publicationNotes())),
            ("issues", .number(catalog.position))]
        if let evidence { fields.append(("catalog", evidence)) }
        let manifest = try await uploadJSON(.object(fields), name: "history-source.json", maximum: 16384)
        try source.verifyUnchanged()
        try await check()
        let reference = try JSONDecoder().decode(ChatHistorySource.self, from: manifest.data())
        let published = try await api.publishPrivateChatHistory(preparation, source: reference)
        try await check()
        return published
    }
}
