import Foundation

enum WhatsAppTranscriptDialect: String, Sendable {
    case bracketedNumeric = "bracketed_numeric"
    case dashNumeric = "dash_numeric"
}


enum WhatsAppTranscript {
    struct Header {
        let payload: Int
        let time: String
    }
    struct Record {
        let ordinal: UInt64
        let offset: UInt64
        let raw: Data
        let header: Header?
        let warnings: Set<String>
    }
    private static func expression(_ pattern: String, options: NSRegularExpression.Options = []) throws -> NSRegularExpression {
        try NSRegularExpression(pattern: pattern, options: options)
    }
    private static func headerExpression(_ dialect: WhatsAppTranscriptDialect) throws -> NSRegularExpression {
        let date = "[0-9]{1,4}(?<separator>[./-])[0-9]{1,2}\\k<separator>[0-9]{2,4}"
        let time = "[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?(?:[ \u{00a0}\u{202f}]?[aApP]\\.?[mM]\\.?)?"
        let stamp = "(?<timestamp>" + date + ",[ \u{00a0}\u{202f}]+" + time + ")"
        let start = "\\A\u{feff}?[\u{200e}\u{200f}]*"
        let pattern = dialect == .bracketedNumeric ? start + "\\[" + stamp + "\\] (?<payload>.*)\\z" : start + stamp + " - (?<payload>.*)\\z"
        return try expression(pattern, options: .dotMatchesLineSeparators)
    }
    static func records(in directory: WhatsAppDirectory, name: String, dialect: WhatsAppTranscriptDialect,
                        cancellation: () throws -> Void, consume: (Record) throws -> Void) throws {
        let file = try directory.read(name)
        let stamp = try WhatsAppFileStamp(file.fileDescriptor)
        let signature = try file.read(upToCount: 512) ?? Data()
        try whatsappRequire(![Data([0x50, 0x4b, 3, 4]), Data([0x50, 0x4b, 5, 6]), Data([0x50, 0x4b, 7, 8]),
            Data([0x1f, 0x8b]), Data([0xfd, 0x37, 0x7a, 0x58, 0x5a])].contains(where: { signature.starts(with: $0) }) &&
            !(signature.count >= 262 && Data(signature[257..<262]) == Data("ustar".utf8)), "archive_is_not_transcript")
        try file.seek(toOffset: 0)
        let lines = WhatsAppLines(file, maximum: 1024 * 1024)
        let headers = try headerExpression(dialect)
        let headerLike = try expression("\\A[\u{feff}\u{200e}\u{200f}]*\\[?[0-9]{1,4}[./-]")
        var offset: UInt64 = 0, start: UInt64 = 0, ordinal: UInt64 = 0, parsed: UInt64 = 0
        var pending = Data(), selected: Header?, warnings = Set<String>()
        while let raw = try lines.next() {
            try cancellation()
            try whatsappRequire(UInt64(raw.count) <= stamp.size - offset, "transcript_grew")
            guard let line = String(validating: raw, as: UTF8.self) else { throw WhatsAppSourceError("transcript_requires_strict_utf8") }
            try whatsappRequire(!line.unicodeScalars.contains { ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127 } &&
                !line.replacingOccurrences(of: "\r\n", with: "").contains("\r"), "unsupported_text_control_or_line_ending")
            let range = NSRange(location: 0, length: (line as NSString).length)
            let match = headers.firstMatch(in: line, range: range)
            if match != nil && !pending.isEmpty {
                ordinal = try WhatsAppSourceAdapter.add(ordinal, 1)
                try consume(Record(ordinal: ordinal, offset: start, raw: pending, header: selected, warnings: warnings))
                start = offset; pending = Data(); warnings = []
            }
            if let match {
                selected = Header(payload: match.range(withName: "payload").location,
                    time: (line as NSString).substring(with: match.range(withName: "timestamp")))
                parsed = try WhatsAppSourceAdapter.add(parsed, 1)
            } else if headerLike.firstMatch(in: line, range: range) != nil { warnings.insert("unrecognized_timestamp_like_line_retained") }
            try whatsappRequire(raw.count <= 8 * 1024 * 1024 - pending.count, "transcript_record_workspace_limit")
            pending.append(raw); offset += UInt64(raw.count)
        }
        try whatsappRequire(offset == stamp.size && parsed > 0, "no_supported_transcript_boundaries")
        try whatsappRequire(try WhatsAppFileStamp(file.fileDescriptor) == stamp, "transcript_changed")
        if !pending.isEmpty {
            try consume(Record(ordinal: WhatsAppSourceAdapter.add(ordinal, 1), offset: start, raw: pending, header: selected, warnings: warnings))
        }
    }

    static func literalMarkdown(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            var content = line, prefix = ""
            if content.utf8.first == 32 { prefix = "&#32;"; content = String(decoding: content.utf8.dropFirst(), as: UTF8.self) }
            else if content.utf8.first == 9 { prefix = "&#9;"; content = String(decoding: content.utf8.dropFirst(), as: UTF8.self) }
            return prefix + content.unicodeScalars.map { scalar in
                let escaped = (33...47).contains(scalar.value) || (58...64).contains(scalar.value) ||
                    (91...96).contains(scalar.value) || (123...126).contains(scalar.value)
                return (escaped ? "\\" : "") + String(scalar)
            }.joined()
        }.joined(separator: "\\\n")
    }

    static func descriptorBytes(_ value: WhatsAppJSON) throws -> Data {
        let author = value["authorship"], source = author["source"]
        let type = try author["type"].text
        try whatsappRequire(["speaker", "system", "unclassified"].contains(type), "invalid_exported_attribution")
        var attribution: [(String, WhatsAppJSON)] = [("type", .string(type))]
        if type == "speaker" { attribution.append(("label", .string(try author["label"].text))) }
        attribution.append(("source", .object([
            ("source_record_id", .string(try source["source_record_id"].text)), ("source_position", .number(try source["source_position"].integer)),
            ("source_time", source["source_time"]), ("notes", .string(try source["notes"].text))])))
        let assets = try value["assets"].values.map { asset in
            WhatsAppJSON.object([("name", .string(try asset["name"].text)), ("media_type", .string(try asset["media_type"].text)),
                ("size", .number(try asset["size"].integer)), ("sha256", .string(try asset["sha256"].text))])
        }
        return WhatsAppJSON.object([("body", .string(try value["body"].text)), ("authorship", .object(attribution)),
            ("created_at", value["created_at"]), ("assets", .array(assets))]).data()
    }

    static func normalize(_ record: Record, transcriptID: String, scope: WhatsAppJSON, namespace: String,
                          lookup: (String) throws -> WhatsAppJSON?) throws -> (WhatsAppJSON, [WhatsAppJSON]) {
        var warnings = record.warnings, bodyStart = 0, speaker: String?, timestamp: WhatsAppJSON = .null, kind = "unparsed"
        if let header = record.header {
            guard let first = String(validating: record.raw.prefix { $0 != 10 }, as: UTF8.self) else { throw WhatsAppSourceError("transcript_requires_strict_utf8") }
            let text = first as NSString
            var characters = header.payload
            let payload = text.substring(from: characters)
            if let split = payload.range(of: ": "), split.lowerBound != payload.startIndex {
                let label = String(payload[..<split.lowerBound])
                if label.utf8.count <= 256 && label.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                    speaker = label; characters += (label as NSString).length + 2; kind = "claimed_speaker"
                } else { warnings.insert("unsupported_speaker_label_retained_in_body") }
            } else { kind = "system_or_unattributed" }
            bodyStart = text.substring(to: characters).utf8.count
            var ambiguities: [WhatsAppJSON] = [.string("source_calendar_date_order_year_timezone_unverified")]
            let clock = try expression("[ \u{00a0}\u{202f}]*([0-9]+):([0-9]+)(?::([0-9]+))?")
            let clockText = String(header.time.split(separator: ",", maxSplits: 1)[1]) as NSString
            if let match = clock.firstMatch(in: clockText as String, range: NSRange(location: 0, length: clockText.length)) {
                let hour = Int(clockText.substring(with: match.range(at: 1))) ?? 99
                let minute = Int(clockText.substring(with: match.range(at: 2))) ?? 99
                let secondsRange = match.range(at: 3)
                let seconds = secondsRange.location == NSNotFound ? 0 : Int(clockText.substring(with: secondsRange)) ?? 99
                if hour > 23 || minute > 59 || seconds > 59 {
                    ambiguities.append(.string("clock_fields_outside_conventional_range")); warnings.insert("invalid_clock_claim_retained")
                }
            }
            timestamp = .object([("text", .string(header.time)), ("absolute_ms", .null), ("ambiguities", .array(ambiguities))])
        } else { warnings.insert("unparsed_preamble_retained") }
        let bodyBytes = Data(record.raw.dropFirst(bodyStart))
        try whatsappRequire(bodyBytes.count <= 65536, "history_message_markdown_body_bound")
        guard let body = String(validating: bodyBytes, as: UTF8.self) else { throw WhatsAppSourceError("transcript_requires_strict_utf8") }
        let markdown = literalMarkdown(body)
        try whatsappRequire(markdown.utf8.count <= 65536, "history_message_markdown_body_bound")
        let (media, mediaWarnings) = try mediaReferences(body, scope: scope, namespace: namespace, lookup: lookup)
        warnings.formUnion(mediaWarnings)
        if body.unicodeScalars.contains(where: { ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.properties.generalCategory == .format }) {
            warnings.insert("source_control_or_directional_characters_are_untrusted")
        }
        let sortedWarnings = warnings.sorted()
        var references: [WhatsAppJSON] = [], selected = Set<String>()
        for item in media {
            guard let id = item["file_id"].optionalText, !selected.contains(id), let reference = try lookup(id) else { continue }
            if try reference["original"]["bytes"].integer > 0 {
                try whatsappRequire(references.count < 32 && reference["original"]["bytes"].integer <= 64 * 1024 * 1024 * 1024, "history_message_attachment_bound")
                references.append(reference); selected.insert(id)
            }
        }
        let id = WhatsAppSourceAdapter.opaqueID(scope: scope, namespace: namespace, kind: "record",
            value: .array([.number(record.ordinal), .number(record.offset), .string(WhatsAppJSON.digest(record.raw))]))
        var attribution: [(String, WhatsAppJSON)] = [("type", .string(speaker != nil ? "speaker" : kind == "system_or_unattributed" ? "system" : "unclassified"))]
        if let speaker { attribution.append(("label", .string(speaker))) }
        attribution.append(("source", .object([("source_record_id", .string(id)), ("source_position", .number(record.ordinal - 1)),
            ("source_time", record.header.map { .string($0.time) } ?? .null),
            ("notes", .string((["Unverified export claims; calendar/year/timezone not inferred"] + sortedWarnings).joined(separator: "; ")))])))
        let assets = try references.map { reference in
            WhatsAppJSON.object([("name", reference["original_name"]), ("media_type", .string("application/octet-stream")),
                ("size", .number(try reference["original"]["bytes"].integer)), ("sha256", reference["original"]["sha256"])])
        }
        let descriptor = WhatsAppJSON.object([("body", .string(markdown)), ("authorship", .object(attribution)), ("created_at", .null), ("assets", .array(assets))])
        let item = WhatsAppJSON.object([("id", .string(id)), ("ordinal", .number(record.ordinal)),
            ("source_span", .object([("file_id", .string(transcriptID)), ("offset", .number(record.offset)),
                ("bytes", .number(UInt64(record.raw.count))), ("sha256", .string(WhatsAppJSON.digest(record.raw)))])),
            ("body_span", .object([("file_id", .string(transcriptID)), ("offset", .number(try WhatsAppSourceAdapter.add(record.offset, UInt64(bodyStart)))),
                ("bytes", .number(UInt64(bodyBytes.count))), ("sha256", .string(WhatsAppJSON.digest(bodyBytes)))])),
            ("attribution", .object([("kind", .string(kind)), ("claimed_label", speaker.map(WhatsAppJSON.string) ?? .null)])),
            ("source_timestamp", timestamp), ("body_text", .string(body)), ("media", .array(media)),
            ("warnings", .array(sortedWarnings.map(WhatsAppJSON.string))), ("descriptor", descriptor)])
        return (item, references)
    }

    private static func mediaReferences(_ body: String, scope: WhatsAppJSON, namespace: String,
                                       lookup: (String) throws -> WhatsAppJSON?) throws -> ([WhatsAppJSON], Set<String>) {
        let pattern = try expression("<attached: (?<ios>[^\\r\\n<>]+)>|(?<omitted><(?:media|image|video|audio|sticker|document) omitted>)", options: .caseInsensitive)
        let previewSuffixes: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "mp4", "mov", "opus", "ogg", "m4a", "mp3", "pdf"]
        var result: [WhatsAppJSON] = [], warnings = Set<String>(), lineOffset: UInt64 = 0
        var start = body.unicodeScalars.startIndex, cursor = start
        func line(_ line: String) throws {
            let text = line as NSString
            var candidates: [(Int, Int, String?)] = []
            var ios = 0, omitted = 0
            pattern.enumerateMatches(in: line, range: NSRange(location: 0, length: text.length)) { match, _, _ in
                guard let match else { return }
                let name = match.range(withName: "ios")
                candidates.append((match.range.location, NSMaxRange(match.range), name.location == NSNotFound ? nil : text.substring(with: name)))
                if name.location == NSNotFound { omitted += 1 } else { ios += 1 }
            }
            let lower = line.lowercased()
            let android = (lower as NSString).range(of: " (file attached)")
            let hasAndroid = android.location != NSNotFound && android.location > 0
            if hasAndroid { candidates.append((0, NSMaxRange(android), text.substring(to: android.location))) }
            try whatsappRequire(result.count + candidates.count <= 256, "record_media_reference_workspace_limit")
            func occurrences(_ marker: String) -> Int { lower.components(separatedBy: marker).count - 1 }
            if occurrences("<attached:") > ios || occurrences("omitted>") > omitted || occurrences("(file attached)") > (hasAndroid ? 1 : 0) {
                warnings.insert("unparsed_media_marker_retained")
            }
            for (begin, end, claim) in candidates.sorted(by: { $0.0 < $1.0 }) {
                var fileID: WhatsAppJSON = .null, status = "unavailable"
                if let claim {
                    if !WhatsAppSourceAdapter.safeName(claim) {
                        status = "unsafe_or_unsupported_reference"; warnings.insert("unsafe_or_unsupported_media_reference_not_followed")
                    } else {
                        let identity = WhatsAppSourceAdapter.fileID(scope: scope, namespace: namespace, name: claim)
                        if let fact = try lookup(identity) {
                            fileID = .string(identity); status = "present"
                            if try fact["original"]["bytes"].integer == 0 { warnings.insert("empty_supplied_media_retained") }
                            if !previewSuffixes.contains((claim as NSString).pathExtension.lowercased()) { warnings.insert("media_preview_unsupported_original_retained") }
                        } else { warnings.insert("referenced_media_not_supplied") }
                    }
                } else { warnings.insert("export_reports_omitted_media") }
                result.append(.object([("body_offset_bytes", .number(try WhatsAppSourceAdapter.add(lineOffset, UInt64(text.substring(to: begin).utf8.count)))),
                    ("body_length_bytes", .number(UInt64(text.substring(with: NSRange(location: begin, length: end - begin)).utf8.count))),
                    ("source_name", claim.map(WhatsAppJSON.string) ?? .null), ("file_id", fileID), ("status", .string(status))]))
            }
            lineOffset = try WhatsAppSourceAdapter.add(lineOffset, UInt64(line.utf8.count))
        }
        while cursor < body.unicodeScalars.endIndex {
            let scalar = body.unicodeScalars[cursor].value
            cursor = body.unicodeScalars.index(after: cursor)
            if [10, 13, 133, 8232, 8233].contains(scalar) {
                if scalar == 13, cursor < body.unicodeScalars.endIndex, body.unicodeScalars[cursor].value == 10 { cursor = body.unicodeScalars.index(after: cursor) }
                try line(String(body[start..<cursor])); start = cursor
            }
        }
        if start < cursor { try line(String(body[start..<cursor])) }
        return (result, warnings)
    }
}
