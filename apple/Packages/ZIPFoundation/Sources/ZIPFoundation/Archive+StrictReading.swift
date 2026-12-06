import Foundation

extension Archive {
    public enum StrictReadingError: Error {
        case malformedArchive
        case unsupportedArchive
    }

    private func strictRequire(_ condition: Bool, unsupported: Bool = false) throws {
        guard condition else {
            throw unsupported ? StrictReadingError.unsupportedArchive : StrictReadingError.malformedArchive
        }
    }

    private func strictEnd(_ start: UInt64, _ size: UInt64, limit: UInt64) throws -> UInt64 {
        try strictRequire(start <= limit && size <= limit - start)
        return start + size
    }

    private func strictRead<Value: DataSerializable>(_ type: Value.Type, at offset: UInt64,
                                                    limit: UInt64) throws -> Value {
        _ = try strictEnd(offset, UInt64(Value.size), limit: limit)
        try strictRequire(offset <= UInt64(Int64.max) && fseeko(archiveFile, off_t(offset), SEEK_SET) == 0)
        let fixed = try Data.readChunk(of: Value.size, from: archiveFile)
        guard let value = Value(data: fixed, additionalDataProvider: { count in
            let position = ftello(self.archiveFile)
            try self.strictRequire(position >= 0 && count >= 0)
            _ = try self.strictEnd(UInt64(position), UInt64(count), limit: limit)
            return try Data.readChunk(of: count, from: self.archiveFile)
        }) else { throw StrictReadingError.malformedArchive }
        return value
    }

    private func strictZIP64(_ data: Data, fields: [Entry.ZIP64ExtendedInformation.Field]) throws
        -> Entry.ZIP64ExtendedInformation? {
        var position = 0
        var result: Entry.ZIP64ExtendedInformation?
        while position < data.count {
            try strictRequire(data.count - position >= 4)
            let identifier: UInt16 = data.scanValue(start: position)
            let size: UInt16 = data.scanValue(start: position + 2)
            try strictRequire(Int(size) <= data.count - position - 4)
            let end = position + 4 + Int(size)
            if identifier == ExtraFieldHeaderID.zip64ExtendedInformation.rawValue {
                try strictRequire(result == nil && !fields.isEmpty)
                result = Entry.ZIP64ExtendedInformation(data: data.subdata(in: position..<end), fields: fields)
                try strictRequire(result != nil)
            }
            position = end
        }
        try strictRequire(fields.isEmpty || result != nil)
        return result
    }

    private func strictDescriptor<Value: BinaryInteger>(at offset: UInt64, limit: UInt64,
                                                       sizes: Value.Type) throws -> Entry.DataDescriptor<Value> {
        _ = try strictEnd(offset, UInt64(Entry.DataDescriptor<Value>.size), limit: limit)
        try strictRequire(fseeko(archiveFile, off_t(offset), SEEK_SET) == 0)
        let signature = try Data.readChunk(of: 4, from: archiveFile)
        try strictRequire(signature.count == 4)
        let tag: UInt32 = signature.scanValue(start: 0)
        try strictRequire(tag == UInt32(dataDescriptorStructSignature), unsupported: true)
        return try strictRead(Entry.DataDescriptor<Value>.self, at: offset, limit: limit)
    }

    public func forEachStrictEntry(checkCancellation: () throws -> Void = {},
                                   _ consume: (Entry) throws -> Void) throws {
        try checkCancellation()
        try strictRequire(accessMode == .read, unsupported: true)
        try strictRequire(fseeko(archiveFile, 0, SEEK_END) == 0)
        let signedLength = ftello(archiveFile)
        try strictRequire(signedLength >= 0)
        let length = UInt64(signedLength)
        let tailSize = UInt64(EndOfCentralDirectoryRecord.size) + UInt64(endOfCentralDirectoryRecord.zipFileCommentLength)
        try strictRequire(tailSize <= length)
        let tailOffset = length - tailSize
        let tail = try strictRead(EndOfCentralDirectoryRecord.self, at: tailOffset, limit: length)
        try strictRequire(tail.data == endOfCentralDirectoryRecord.data && tail.numberOfDisk == 0 && tail.numberOfDiskStart == 0)
        let directoryStart = offsetToStartOfCentralDirectory
        let directoryEnd = try strictEnd(directoryStart, sizeOfCentralDirectory, limit: tailOffset)
        let count = totalNumberOfEntriesInCentralDirectory
        try strictRequire(count <= sizeOfCentralDirectory / UInt64(CentralDirectoryStructure.size))
        if let extended = zip64EndOfCentralDirectory {
            let trailerSize = UInt64(ZIP64EndOfCentralDirectoryRecord.size + ZIP64EndOfCentralDirectoryLocator.size)
            try strictRequire(trailerSize <= tailOffset && directoryEnd == tailOffset - trailerSize)
            let record = try strictRead(ZIP64EndOfCentralDirectoryRecord.self, at: directoryEnd, limit: tailOffset)
            let locator = try strictRead(ZIP64EndOfCentralDirectoryLocator.self,
                at: directoryEnd + UInt64(ZIP64EndOfCentralDirectoryRecord.size), limit: tailOffset)
            try strictRequire(record.data == extended.record.data && locator.data == extended.locator.data)
            try strictRequire(record.sizeOfZIP64EndOfCentralDirectoryRecord == 44 && record.versionNeededToExtract == 45 &&
                record.numberOfDisk == 0 && record.numberOfDiskStart == 0 && locator.numberOfDiskWithZIP64EOCDRecordStart == 0 &&
                locator.totalNumberOfDisk == 1 && locator.relativeOffsetOfZIP64EOCDRecord == directoryEnd, unsupported: true)
            try strictRequire(record.totalNumberOfEntriesOnDisk == count &&
                (tail.totalNumberOfEntriesOnDisk == .max || UInt64(tail.totalNumberOfEntriesOnDisk) == count) &&
                (tail.totalNumberOfEntriesInCentralDirectory == .max || UInt64(tail.totalNumberOfEntriesInCentralDirectory) == count) &&
                (tail.sizeOfCentralDirectory == .max || UInt64(tail.sizeOfCentralDirectory) == sizeOfCentralDirectory) &&
                (tail.offsetToStartOfCentralDirectory == .max || UInt64(tail.offsetToStartOfCentralDirectory) == directoryStart))
        } else {
            try strictRequire(directoryEnd == tailOffset && tail.totalNumberOfEntriesOnDisk == tail.totalNumberOfEntriesInCentralDirectory &&
                tail.totalNumberOfEntriesInCentralDirectory != .max && tail.sizeOfCentralDirectory != .max &&
                tail.offsetToStartOfCentralDirectory != .max)
        }
        var centralOffset = directoryStart
        var localEnd: UInt64 = 0
        var consumed: UInt64 = 0
        while consumed < count {
            try checkCancellation()
            let central = try strictRead(CentralDirectoryStructure.self, at: centralOffset, limit: directoryEnd)
            let centralSize = UInt64(CentralDirectoryStructure.size) + UInt64(central.fileNameLength) +
                UInt64(central.extraFieldLength) + UInt64(central.fileCommentLength)
            let nextCentral = try strictEnd(centralOffset, centralSize, limit: directoryEnd)
            let extended = try strictZIP64(central.extraFieldData, fields: central.validFields)
            let localOffset = central.relativeOffsetOfLocalHeader == .max ? extended!.relativeOffsetOfLocalHeader : UInt64(central.relativeOffsetOfLocalHeader)
            let compressed = central.compressedSize == .max ? extended!.compressedSize : UInt64(central.compressedSize)
            let uncompressed = central.uncompressedSize == .max ? extended!.uncompressedSize : UInt64(central.uncompressedSize)
            let disk = central.diskNumberStart == .max ? extended!.diskNumberStart : UInt32(central.diskNumberStart)
            try strictRequire(disk == 0 && localOffset == localEnd, unsupported: true)
            try strictRequire(central.versionNeededToExtract <= 45 && central.generalPurposeBitFlag & ~UInt16(0x080e) == 0 &&
                CompressionMethod(rawValue: central.compressionMethod) != nil, unsupported: true)
            let minimumVersion: UInt16 = central.isZIP64 ? 45 : (central.compressionMethod == 8 ? 20 : 10)
            try strictRequire(central.versionNeededToExtract >= minimumVersion &&
                (central.compressionMethod != 0 || central.generalPurposeBitFlag & 6 == 0), unsupported: true)
            try strictRequire(central.compressionMethod != 0 || compressed == uncompressed)
            try strictRequire(uncompressed <= UInt64(Int64.max))
            let encoding = central.usesUTF8PathEncoding ? String.Encoding.utf8 : .codepage437
            try strictRequire(central.usesUTF8PathEncoding ? String(validating: central.fileNameData, as: UTF8.self) != nil :
                String(data: central.fileNameData, encoding: encoding) != nil)
            let local = try strictRead(LocalFileHeader.self, at: localOffset, limit: directoryStart)
            let localExtended = try strictZIP64(local.extraFieldData, fields: local.validFields)
            let localCompressed = local.compressedSize == .max ? localExtended!.compressedSize : UInt64(local.compressedSize)
            let localUncompressed = local.uncompressedSize == .max ? localExtended!.uncompressedSize : UInt64(local.uncompressedSize)
            try strictRequire(local.fileNameData == central.fileNameData && local.generalPurposeBitFlag == central.generalPurposeBitFlag &&
                local.compressionMethod == central.compressionMethod && local.versionNeededToExtract == central.versionNeededToExtract &&
                local.lastModFileTime == central.lastModFileTime && local.lastModFileDate == central.lastModFileDate)
            let dataStart = try strictEnd(localOffset, UInt64(LocalFileHeader.size) + UInt64(local.fileNameLength) +
                UInt64(local.extraFieldLength), limit: directoryStart)
            let dataEnd = try strictEnd(dataStart, compressed, limit: directoryStart)
            var descriptor: DataDescriptor?
            var descriptor64: ZIP64DataDescriptor?
            var nextLocal = dataEnd
            if central.usesDataDescriptor {
                try strictRequire((local.crc32 == 0 || local.crc32 == central.crc32) &&
                    (localCompressed == 0 || localCompressed == compressed) && (localUncompressed == 0 || localUncompressed == uncompressed))
                if central.isZIP64 {
                    let value = try strictDescriptor(at: dataEnd, limit: directoryStart, sizes: UInt64.self)
                    try strictRequire(value.crc32 == central.crc32 && value.compressedSize == compressed && value.uncompressedSize == uncompressed)
                    descriptor64 = value
                    nextLocal = try strictEnd(dataEnd, UInt64(ZIP64DataDescriptor.size), limit: directoryStart)
                } else {
                    let value = try strictDescriptor(at: dataEnd, limit: directoryStart, sizes: UInt32.self)
                    try strictRequire(value.crc32 == central.crc32 && UInt64(value.compressedSize) == compressed && UInt64(value.uncompressedSize) == uncompressed)
                    descriptor = value
                    nextLocal = try strictEnd(dataEnd, UInt64(DataDescriptor.size), limit: directoryStart)
                }
            } else {
                try strictRequire(local.crc32 == central.crc32 && localCompressed == compressed && localUncompressed == uncompressed)
            }
            guard let entry = Entry(centralDirectoryStructure: central, localFileHeader: local,
                                    dataDescriptor: descriptor, zip64DataDescriptor: descriptor64) else {
                throw StrictReadingError.unsupportedArchive
            }
            try consume(entry)
            centralOffset = nextCentral
            localEnd = nextLocal
            consumed += 1
        }
        try checkCancellation()
        try strictRequire(consumed == count && centralOffset == directoryEnd && localEnd == directoryStart)
        try strictRequire(fseeko(archiveFile, 0, SEEK_END) == 0 && ftello(archiveFile) == signedLength)
    }
}
