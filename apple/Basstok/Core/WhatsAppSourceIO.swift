import CryptoKit
import Darwin
import Foundation

struct WhatsAppSourceError: Error, Equatable {
    let code: String
    init(_ code: String) { self.code = code }
}

func whatsappRequire(_ condition: Bool, _ code: String) throws {
    guard condition else { throw WhatsAppSourceError(code) }
}

indirect enum WhatsAppJSON: Decodable, Sendable {
    case null, bool(Bool), number(UInt64), string(String), array([WhatsAppJSON]), object([(String, WhatsAppJSON)])

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: any Decoder) throws {
        if let fields = try? decoder.container(keyedBy: Key.self) {
            self = .object(try fields.allKeys.map { ($0.stringValue, try fields.decode(Self.self, forKey: $0)) })
        } else if var values = try? decoder.unkeyedContainer() {
            var result: [Self] = []
            while !values.isAtEnd { result.append(try values.decode(Self.self)) }
            self = .array(result)
        } else {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .null }
            else if let flag = try? value.decode(Bool.self) { self = .bool(flag) }
            else if let integer = try? value.decode(UInt64.self) { self = .number(integer) }
            else { self = .string(try value.decode(String.self)) }
        }
    }

    subscript(_ key: String) -> Self {
        if case let .object(values) = self { return values.first { $0.0 == key }?.1 ?? .null }
        return .null
    }
    var text: String { get throws { guard case let .string(value) = self else { throw WhatsAppSourceError("invalid_spool_string") }; return value } }
    var integer: UInt64 { get throws { guard case let .number(value) = self else { throw WhatsAppSourceError("invalid_spool_integer") }; return value } }
    var values: [Self] { get throws { guard case let .array(value) = self else { throw WhatsAppSourceError("invalid_spool_array") }; return value } }
    var optionalText: String? { if case let .string(value) = self { value } else { nil } }

    func data(sorted: Bool = false) -> Data {
        var result = Data()
        append(to: &result, sorted: sorted)
        return result
    }
    private func append(to result: inout Data, sorted: Bool) {
        switch self {
        case .null: result.append(contentsOf: "null".utf8)
        case let .bool(value): result.append(contentsOf: (value ? "true" : "false").utf8)
        case let .number(value): result.append(contentsOf: String(value).utf8)
        case let .string(value):
            result.append(34)
            for scalar in value.unicodeScalars {
                switch scalar.value {
                case 34: result.append(contentsOf: "\\\"".utf8)
                case 92: result.append(contentsOf: "\\\\".utf8)
                case 8: result.append(contentsOf: "\\b".utf8)
                case 9: result.append(contentsOf: "\\t".utf8)
                case 10: result.append(contentsOf: "\\n".utf8)
                case 12: result.append(contentsOf: "\\f".utf8)
                case 13: result.append(contentsOf: "\\r".utf8)
                case 0..<32: result.append(contentsOf: String(format: "\\u%04x", scalar.value).utf8)
                default: result.append(contentsOf: String(scalar).utf8)
                }
            }
            result.append(34)
        case let .array(values):
            result.append(91)
            for (index, value) in values.enumerated() {
                if index != 0 { result.append(44) }
                value.append(to: &result, sorted: sorted)
            }
            result.append(93)
        case let .object(values):
            let ordered = sorted ? values.sorted { Self.less($0.0, $1.0) } : values
            result.append(123)
            for (index, value) in ordered.enumerated() {
                if index != 0 { result.append(44) }
                Self.string(value.0).append(to: &result, sorted: sorted)
                result.append(58)
                value.1.append(to: &result, sorted: sorted)
            }
            result.append(125)
        }
    }
    static func less(_ first: String, _ second: String) -> Bool { first.utf8.lexicographicallyPrecedes(second.utf8) }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func chain(_ previous: String, _ descriptor: Data) -> String { digest(Data((previous + ":" + digest(descriptor)).utf8)) }
}

struct WhatsAppFileStamp: Equatable, Sendable {
    let fields: [UInt64]
    let size: UInt64
    init(_ descriptor: Int32, regular: Bool = true) throws {
        var info = stat()
        try whatsappRequire(fstat(descriptor, &info) == 0 && info.st_size >= 0, "file_stat_failed")
        if regular { try whatsappRequire(info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1, "linked_or_nonregular_source") }
        size = UInt64(info.st_size)
        fields = [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino), UInt64(info.st_mode), UInt64(info.st_nlink), size,
            UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)), UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec)),
            UInt64(bitPattern: Int64(info.st_ctimespec.tv_sec)), UInt64(bitPattern: Int64(info.st_ctimespec.tv_nsec))]
    }
}

final class WhatsAppDirectory {
    let descriptor: Int32
    let url: URL
    init(_ url: URL) throws {
        try whatsappRequire(url.isFileURL && !url.pathComponents.contains(".."), "unsafe_directory_path")
        let selected = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
        try whatsappRequire(selected >= 0, "unsafe_directory_path")
        descriptor = selected; self.url = url
    }
    init(parent: WhatsAppDirectory, name: String) throws {
        try whatsappRequire(WhatsAppSourceAdapter.safeName(name), "unsafe_directory_path")
        let selected = openat(parent.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try whatsappRequire(selected >= 0, "unsafe_directory_path")
        descriptor = selected; url = parent.url.appendingPathComponent(name, isDirectory: true)
    }
    deinit { close(descriptor) }

    func read(_ name: String) throws -> FileHandle {
        try whatsappRequire(WhatsAppSourceAdapter.safeName(name), "unsafe_source_filename")
        let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        try whatsappRequire(file >= 0, "source_file_unavailable")
        do { _ = try WhatsAppFileStamp(file) }
        catch { close(file); throw error }
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
    func create(_ name: String) throws -> FileHandle {
        try whatsappRequire(WhatsAppSourceAdapter.safeName(name), "unsafe_output_filename")
        let file = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try whatsappRequire(file >= 0, "private_output_failed")
        return FileHandle(fileDescriptor: file, closeOnDealloc: true)
    }
    func eachName(_ consume: (String) throws -> Void) throws {
        let copied = dup(descriptor)
        guard copied >= 0, let stream = fdopendir(copied) else { if copied >= 0 { close(copied) }; throw WhatsAppSourceError("directory_enumeration_failed") }
        defer { closedir(stream) }
        rewinddir(stream)
        while true {
            errno = 0
            guard let entry = readdir(stream) else { try whatsappRequire(errno == 0, "directory_enumeration_failed"); break }
            let name: String? = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingUTF8: $0) }
            }
            guard let name else { throw WhatsAppSourceError("invalid_filename_utf8") }
            if name != "." && name != ".." { try consume(name) }
        }
    }
    func scan(_ name: String, cancellation: () throws -> Void, consume: (Data) throws -> Void = { _ in }) throws -> (UInt64, String, WhatsAppFileStamp) {
        let file = try read(name)
        defer { try? file.close() }
        let before = try WhatsAppFileStamp(file.fileDescriptor)
        var size: UInt64 = 0, digest = SHA256()
        while true {
            try cancellation()
            guard let bytes = try file.read(upToCount: 65536), !bytes.isEmpty else { break }
            try whatsappRequire(UInt64(bytes.count) <= before.size - size, "source_grew_during_read")
            size += UInt64(bytes.count); digest.update(data: bytes); try consume(bytes)
        }
        try whatsappRequire(size == before.size && (try WhatsAppFileStamp(file.fileDescriptor)) == before, "source_changed_during_read")
        let selected = try read(name)
        defer { try? selected.close() }
        try whatsappRequire(try WhatsAppFileStamp(selected.fileDescriptor) == before, "source_path_replaced")
        return (size, digest.finalize().map { String(format: "%02x", $0) }.joined(), before)
    }
    func write(_ name: String, _ bytes: Data) throws {
        let file = try create(name)
        defer { try? file.close() }
        try file.write(contentsOf: bytes)
    }
}

final class WhatsAppLines {
    private let file: FileHandle
    private var buffer = Data()
    private var offset = 0
    private var ended = false
    let maximum: Int
    init(_ file: FileHandle, maximum: Int) { self.file = file; self.maximum = maximum }
    deinit { try? file.close() }
    func next() throws -> Data? {
        while true {
            if let newline = buffer[offset...].firstIndex(of: 10) {
                let end = newline + 1
                try whatsappRequire(end - offset <= maximum, "line_workspace_limit")
                let row = Data(buffer[offset..<end]); offset = end
                return row
            }
            if ended {
                guard offset < buffer.count else { return nil }
                let row = Data(buffer[offset...]); offset = buffer.count
                try whatsappRequire(row.count <= maximum, "line_workspace_limit")
                return row
            }
            if offset > 0 { buffer = Data(buffer[offset...]); offset = 0 }
            try whatsappRequire(buffer.count <= maximum, "line_workspace_limit")
            let chunk = try file.read(upToCount: min(65536, maximum + 1 - buffer.count)) ?? Data()
            if chunk.isEmpty { ended = true } else { buffer.append(chunk) }
        }
    }
}

enum WhatsAppSpoolSort {
    static func sorted(_ input: String, in directory: WhatsAppDirectory, prefix: String,
                       cancellation: () throws -> Void, consume: (WhatsAppJSON) throws -> Void) throws {
        let decoder = JSONDecoder()
        let rows = WhatsAppLines(try directory.read(input), maximum: 16384)
        var batch: [WhatsAppJSON] = [], runs: UInt64 = 0
        func key(_ row: WhatsAppJSON) throws -> [String] { try row.values.prefix(2).map { try $0.text } }
        func less(_ first: WhatsAppJSON, _ second: WhatsAppJSON) -> Bool {
            guard let left = try? key(first), let right = try? key(second) else { return false }
            for (leftPart, rightPart) in zip(left, right) where !leftPart.utf8.elementsEqual(rightPart.utf8) { return WhatsAppJSON.less(leftPart, rightPart) }
            return false
        }
        func name(_ generation: UInt64, _ run: UInt64) -> String { "\(prefix)-\(generation)-\(run).jsonl" }
        func flush() throws {
            guard !batch.isEmpty else { return }
            let output = try directory.create(name(0, runs)); defer { try? output.close() }
            for row in batch.sorted(by: less) { try output.write(contentsOf: row.data(sorted: true) + Data([10])) }
            batch = []; runs = try WhatsAppSourceAdapter.add(runs, 1)
        }
        while let bytes = try rows.next() {
            try cancellation()
            let row = try decoder.decode(WhatsAppJSON.self, from: bytes)
            _ = try key(row); batch.append(row)
            if batch.count == 256 { try flush() }
        }
        try flush()
        var generation: UInt64 = 0
        while runs > 1 {
            var first: UInt64 = 0, produced: UInt64 = 0
            while first < runs {
                try cancellation()
                let count = Int(min(32, runs - first))
                var streams: [WhatsAppLines] = [], heads: [WhatsAppJSON?] = []
                for index in 0..<count {
                    let stream = WhatsAppLines(try directory.read(name(generation, first + UInt64(index))), maximum: 16384)
                    streams.append(stream)
                    heads.append(try stream.next().map { try decoder.decode(WhatsAppJSON.self, from: $0) })
                }
                let output = try directory.create(name(generation + 1, produced))
                defer { try? output.close() }
                while let index = heads.indices.filter({ heads[$0] != nil }).min(by: { less(heads[$0]!, heads[$1]!) }) {
                    try cancellation()
                    try output.write(contentsOf: heads[index]!.data(sorted: true) + Data([10]))
                    heads[index] = try streams[index].next().map { try decoder.decode(WhatsAppJSON.self, from: $0) }
                }
                for index in 0..<count { try whatsappRequire(unlinkat(directory.descriptor, name(generation, first + UInt64(index)), 0) == 0, "sort_cleanup_failed") }
                first += UInt64(count); produced = try WhatsAppSourceAdapter.add(produced, 1)
            }
            runs = produced; generation = try WhatsAppSourceAdapter.add(generation, 1)
        }
        if runs == 1 {
            let result = WhatsAppLines(try directory.read(name(generation, 0)), maximum: 16384)
            while let bytes = try result.next() { try cancellation(); try consume(decoder.decode(WhatsAppJSON.self, from: bytes)) }
        }
    }
}
