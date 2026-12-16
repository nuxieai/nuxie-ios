import Foundation
import zlib

/// Security limits enforced by `NuxArchiveReader` on `.nux` ZIP archives.
package struct NuxArchiveLimits: Equatable, Sendable {
    package static let defaultMaxEntries = 512
    package static let defaultMaxEntryBytes = 32 * 1024 * 1024
    package static let defaultMaxTotalBytes = 128 * 1024 * 1024
    package static let defaultMaxArchiveFileBytes = (128 + 4) * 1024 * 1024
    package static let defaultMaxCompressionRatio: UInt64 = 100
    package static let ratioGuardMinUncompressed: UInt64 = 64 * 1024

    package let maxEntries: Int
    package let maxEntryBytes: Int
    package let maxTotalBytes: Int
    package let maxArchiveFileBytes: Int
    package let maxCompressionRatio: UInt64

    package static let `default` = NuxArchiveLimits(
        maxEntries: defaultMaxEntries,
        maxEntryBytes: defaultMaxEntryBytes,
        maxTotalBytes: defaultMaxTotalBytes,
        maxArchiveFileBytes: defaultMaxArchiveFileBytes,
        maxCompressionRatio: defaultMaxCompressionRatio
    )

    package init(
        maxEntries: Int = defaultMaxEntries,
        maxEntryBytes: Int = defaultMaxEntryBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxArchiveFileBytes: Int = defaultMaxArchiveFileBytes,
        maxCompressionRatio: UInt64 = defaultMaxCompressionRatio
    ) {
        self.maxEntries = maxEntries
        self.maxEntryBytes = maxEntryBytes
        self.maxTotalBytes = maxTotalBytes
        self.maxArchiveFileBytes = maxArchiveFileBytes
        self.maxCompressionRatio = maxCompressionRatio
    }
}

/// Hardened, bounded `.nux` ZIP archive reader with 1-for-1 security parity with
/// `nux-bundle-verify/src/archive.rs`.
///
/// Defends against Zip Slip (`..`, leading `/`, `\`, NUL), parser differentials
/// (LFH vs CD cross-checks, contiguous non-overlapping local records, zero trailing
/// garbage past EOCD), symlinks / special POSIX modes, encrypted / data-descriptor
/// entries, duplicate paths, zip bombs (entry count, per-entry size, total size,
/// compression ratio, and streaming raw-DEFLATE output cap), and CRC-32 corruption.
package final class NuxArchiveReader: Sendable {
    private static let localFileHeaderSig: UInt32 = 0x0403_4B50
    private static let centralDirHeaderSig: UInt32 = 0x0201_4B50
    private static let eocdSig: UInt32 = 0x0605_4B50

    private static let methodStored: UInt16 = 0
    private static let methodDeflate: UInt16 = 8

    private struct IndexedEntry: Sendable {
        let method: UInt16
        let crc: UInt32
        let uncompressedLength: Int
        let dataRange: Range<Int>
    }

    private let archiveBytes: Data
    private let entries: [String: IndexedEntry]
    private let limits: NuxArchiveLimits

    package var entryPaths: [String] {
        entries.keys.sorted()
    }

    package func contains(_ path: String) -> Bool {
        entries[path] != nil
    }

    package init(data: Data, limits: NuxArchiveLimits = .default) throws {
        if data.count > limits.maxArchiveFileBytes {
            throw NuxError.limitExceeded(
                what: "archive file size",
                limit: UInt64(limits.maxArchiveFileBytes),
                actual: UInt64(data.count)
            )
        }
        guard data.count >= 22 else {
            throw NuxError.invalidArchive("archive too small to contain ZIP End of Central Directory")
        }
        let bytes = Array(data)
        let eocdAt = bytes.count - 22
        guard Self.readU32(bytes, at: eocdAt) == Self.eocdSig else {
            throw NuxError.invalidArchive(
                "missing ZIP EOCD at end of archive (comments or trailing garbage are rejected)"
            )
        }

        let diskNum = Self.readU16(bytes, at: eocdAt + 4)
        let cdDisk = Self.readU16(bytes, at: eocdAt + 6)
        let entriesDisk = Self.readU16(bytes, at: eocdAt + 8)
        let entriesTotal = Int(Self.readU16(bytes, at: eocdAt + 10))
        let cdSize = Int(Self.readU32(bytes, at: eocdAt + 12))
        let cdOffset = Int(Self.readU32(bytes, at: eocdAt + 16))
        let commentLen = Self.readU16(bytes, at: eocdAt + 20)

        guard diskNum == 0, cdDisk == 0, Int(entriesDisk) == entriesTotal, commentLen == 0 else {
            throw NuxError.invalidArchive("multi-disk archives and EOCD comments are rejected")
        }
        if entriesTotal > limits.maxEntries {
            throw NuxError.limitExceeded(
                what: "archive entries",
                limit: UInt64(limits.maxEntries),
                actual: UInt64(entriesTotal)
            )
        }
        let (cdEnd, cdOverflow) = cdOffset.addingReportingOverflow(cdSize)
        guard !cdOverflow, cdEnd == eocdAt else {
            throw NuxError.invalidArchive("central directory does not end immediately before EOCD")
        }

        var indexed: [String: IndexedEntry] = [:]
        indexed.reserveCapacity(entriesTotal)
        var localRanges: [(start: Int, end: Int)] = []
        localRanges.reserveCapacity(entriesTotal)

        var cursor = cdOffset
        var totalUncompressed: Int = 0

        for _ in 0..<entriesTotal {
            let (headerEnd, headerOverflow) = cursor.addingReportingOverflow(46)
            guard !headerOverflow, headerEnd <= cdEnd else {
                throw NuxError.invalidArchive("truncated central directory header")
            }
            guard Self.readU32(bytes, at: cursor) == Self.centralDirHeaderSig else {
                throw NuxError.invalidArchive("invalid central directory entry signature")
            }

            let versionMadeBy = Self.readU16(bytes, at: cursor + 4)
            let flags = Self.readU16(bytes, at: cursor + 8)
            let method = Self.readU16(bytes, at: cursor + 10)
            let crc = Self.readU32(bytes, at: cursor + 16)
            let compressedLen = Int(Self.readU32(bytes, at: cursor + 20))
            let uncompressedLen = Int(Self.readU32(bytes, at: cursor + 24))
            let nameLen = Int(Self.readU16(bytes, at: cursor + 28))
            let extraLen = Int(Self.readU16(bytes, at: cursor + 30))
            let entryCommentLen = Int(Self.readU16(bytes, at: cursor + 32))
            let externalAttrs = Self.readU32(bytes, at: cursor + 38)
            let localOffset = Int(Self.readU32(bytes, at: cursor + 42))

            if (flags & 0x0001) != 0 {
                throw NuxError.invalidArchive("encrypted archive entries are rejected")
            }
            if (flags & 0x0008) != 0 {
                throw NuxError.invalidArchive("data-descriptor archive entries are rejected")
            }
            guard method == Self.methodStored || method == Self.methodDeflate else {
                throw NuxError.invalidArchive("unsupported ZIP compression method \(method)")
            }

            // Reject symlinks or any special POSIX file type when creator OS is Unix (3).
            if (versionMadeBy >> 8) == 3 {
                let fileType = (externalAttrs >> 16) & 0o170000
                if fileType != 0 && fileType != 0o100000 {
                    throw NuxError.invalidArchive(
                        String(format: "non-regular POSIX file mode 0o%o is rejected", fileType)
                    )
                }
            }

            let nameStart = headerEnd
            let (nameEnd, o1) = nameStart.addingReportingOverflow(nameLen)
            let (afterExtra, o2) = nameEnd.addingReportingOverflow(extraLen)
            let (nextCursor, o3) = afterExtra.addingReportingOverflow(entryCommentLen)
            guard !o1, !o2, !o3, nextCursor <= cdEnd else {
                throw NuxError.invalidArchive("central directory entry extends past central directory")
            }

            let nameSlice = bytes[nameStart..<nameEnd]
            guard let path = String(bytes: nameSlice, encoding: .utf8) else {
                throw NuxError.invalidArchive("non-UTF-8 archive entry path")
            }
            do {
                try NuxBundleManifest.validateRelativePath(path, label: "archive entry")
            } catch {
                throw NuxError.invalidArchive("unsafe archive path '\(path)'")
            }
            guard indexed[path] == nil else {
                throw NuxError.invalidArchive("duplicate archive entry '\(path)'")
            }
            if uncompressedLen > limits.maxEntryBytes {
                throw NuxError.limitExceeded(
                    what: "archive entry size",
                    limit: UInt64(limits.maxEntryBytes),
                    actual: UInt64(uncompressedLen)
                )
            }
            let (nextTotal, totalOverflow) = totalUncompressed.addingReportingOverflow(uncompressedLen)
            if totalOverflow || nextTotal > limits.maxTotalBytes {
                throw NuxError.limitExceeded(
                    what: "archive total size",
                    limit: UInt64(limits.maxTotalBytes),
                    actual: totalOverflow ? UInt64.max : UInt64(nextTotal)
                )
            }
            totalUncompressed = nextTotal

            if method == Self.methodDeflate && UInt64(uncompressedLen) > NuxArchiveLimits.ratioGuardMinUncompressed {
                guard compressedLen > 0 else {
                    throw NuxError.invalidArchive("compressed entry '\(path)' has zero compressed bytes")
                }
                let ratio = UInt64(uncompressedLen) / UInt64(compressedLen)
                if ratio > limits.maxCompressionRatio {
                    throw NuxError.limitExceeded(
                        what: "archive compression ratio",
                        limit: limits.maxCompressionRatio,
                        actual: ratio
                    )
                }
            }

            // Cross-check Local File Header against Central Directory.
            let (lfhFixedEnd, lfhO1) = localOffset.addingReportingOverflow(30)
            guard !lfhO1, lfhFixedEnd <= cdOffset else {
                throw NuxError.invalidArchive("local file header out of bounds")
            }
            guard Self.readU32(bytes, at: localOffset) == Self.localFileHeaderSig else {
                throw NuxError.invalidArchive("invalid local file header signature")
            }
            let lfhFlags = Self.readU16(bytes, at: localOffset + 6)
            let lfhMethod = Self.readU16(bytes, at: localOffset + 8)
            let lfhCrc = Self.readU32(bytes, at: localOffset + 14)
            let lfhCompLen = Int(Self.readU32(bytes, at: localOffset + 18))
            let lfhUncompLen = Int(Self.readU32(bytes, at: localOffset + 22))
            let lfhNameLen = Int(Self.readU16(bytes, at: localOffset + 26))
            let lfhExtraLen = Int(Self.readU16(bytes, at: localOffset + 28))

            guard lfhFlags == flags,
                  lfhMethod == method,
                  lfhCrc == crc,
                  lfhCompLen == compressedLen,
                  lfhUncompLen == uncompressedLen,
                  lfhNameLen == nameLen else {
                throw NuxError.invalidArchive("local file header disagrees with central directory for '\(path)'")
            }

            let lfhNameStart = lfhFixedEnd
            let (lfhNameEnd, lfhO2) = lfhNameStart.addingReportingOverflow(lfhNameLen)
            let (dataStart, lfhO3) = lfhNameEnd.addingReportingOverflow(lfhExtraLen)
            let (dataEnd, lfhO4) = dataStart.addingReportingOverflow(compressedLen)
            guard !lfhO2, !lfhO3, !lfhO4, dataEnd <= cdOffset else {
                throw NuxError.invalidArchive("compressed payload for '\(path)' overlaps central directory")
            }
            guard bytes[lfhNameStart..<lfhNameEnd].elementsEqual(nameSlice) else {
                throw NuxError.invalidArchive("local file header filename differs from central directory for '\(path)'")
            }

            localRanges.append((start: localOffset, end: dataEnd))
            indexed[path] = IndexedEntry(
                method: method,
                crc: crc,
                uncompressedLength: uncompressedLen,
                dataRange: dataStart..<dataEnd
            )
            cursor = nextCursor
        }

        guard cursor == cdEnd else {
            throw NuxError.invalidArchive("unexpected trailing bytes in central directory")
        }

        // Verify local file records are disjoint and cover 0..<cdOffset contiguously.
        localRanges.sort { $0.start < $1.start }
        var expectedOffset = 0
        for span in localRanges {
            if span.start < expectedOffset {
                throw NuxError.invalidArchive("overlapping local file records in archive")
            }
            if span.start > expectedOffset {
                throw NuxError.invalidArchive("unindexed bytes between local file records in archive")
            }
            expectedOffset = span.end
        }
        if expectedOffset != cdOffset {
            throw NuxError.invalidArchive("unindexed bytes before central directory in archive")
        }

        self.archiveBytes = data
        self.entries = indexed
        self.limits = limits
    }

    /// Reads and verifies (size cap + raw-DEFLATE bounds + CRC-32) a single archive entry.
    package func readEntry(at path: String, maxBytes: Int? = nil) throws -> Data {
        guard let entry = entries[path] else {
            throw NuxError.bundleNotFound("archive missing entry '\(path)'")
        }
        let ceiling = min(maxBytes ?? limits.maxEntryBytes, limits.maxEntryBytes)
        if entry.uncompressedLength > ceiling {
            throw NuxError.limitExceeded(
                what: "archive entry '\(path)'",
                limit: UInt64(ceiling),
                actual: UInt64(entry.uncompressedLength)
            )
        }

        let start = archiveBytes.index(archiveBytes.startIndex, offsetBy: entry.dataRange.lowerBound)
        let end = archiveBytes.index(archiveBytes.startIndex, offsetBy: entry.dataRange.upperBound)
        let slice = archiveBytes[start..<end]

        let raw: Data
        if entry.method == Self.methodStored {
            guard slice.count == entry.uncompressedLength else {
                throw NuxError.invalidArchive("stored entry '\(path)' size mismatch")
            }
            raw = Data(slice)
        } else {
            raw = try Self.inflateBounded(
                compressed: Data(slice),
                expectedLength: entry.uncompressedLength,
                path: path
            )
        }

        let actualCrc = Self.computeCRC32(raw)
        guard actualCrc == entry.crc else {
            throw NuxError.invalidArchive("CRC-32 mismatch for archive entry '\(path)'")
        }
        return raw
    }

    private static func inflateBounded(
        compressed: Data,
        expectedLength: Int,
        path: String
    ) throws -> Data {
        if expectedLength == 0 {
            // Still validate that the deflate stream terminates cleanly with 0 output bytes.
            return try runRawInflate(compressed: compressed, expectedLength: 0, path: path)
        }
        return try runRawInflate(compressed: compressed, expectedLength: expectedLength, path: path)
    }

    private static func runRawInflate(
        compressed: Data,
        expectedLength: Int,
        path: String
    ) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw NuxError.invalidArchive("failed to initialize zlib inflater for '\(path)'")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(expectedLength, 1024 * 1024))
        let chunkSize = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let inflateResult: Result<Data, NuxError> = compressed.withUnsafeBytes { inputBuffer in
            let inputBase = inputBuffer.bindMemory(to: Bytef.self).baseAddress
            stream.next_in = UnsafeMutablePointer(mutating: inputBase)
            stream.avail_in = uInt(compressed.count)

            while true {
                let remaining = expectedLength - output.count
                // Allocate room for 1 extra byte beyond expectedLength to detect over-expansion.
                let outCap = min(chunkSize, remaining + 1)
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(outCap)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = outCap - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > expectedLength {
                        return .failure(.limitExceeded(
                            what: "inflated archive entry '\(path)'",
                            limit: UInt64(expectedLength),
                            actual: UInt64(output.count + produced)
                        ))
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }

                if status == Z_STREAM_END {
                    if stream.avail_in != 0 {
                        return .failure(.invalidArchive("trailing compressed data in entry '\(path)'"))
                    }
                    if output.count != expectedLength {
                        return .failure(.invalidArchive(
                            "inflated size mismatch for '\(path)': expected \(expectedLength), got \(output.count)"
                        ))
                    }
                    return .success(output)
                }

                if status != Z_OK {
                    return .failure(.invalidArchive("deflate decompression failed for '\(path)' (zlib status \(status))"))
                }
                if produced == 0 && stream.avail_in == 0 {
                    return .failure(.invalidArchive("truncated deflate stream for '\(path)'"))
                }
            }
        }

        return try inflateResult.get()
    }

    private static func computeCRC32(_ data: Data) -> UInt32 {
        var crc = zlib.crc32(0, nil, 0)
        data.withUnsafeBytes { buffer in
            guard let base = buffer.bindMemory(to: Bytef.self).baseAddress else { return }
            var offset = 0
            let maxChunk = Int(uInt.max)
            while offset < data.count {
                let step = min(data.count - offset, maxChunk)
                crc = zlib.crc32(crc, base.advanced(by: offset), uInt(step))
                offset += step
            }
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    private static func readU16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readU32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
