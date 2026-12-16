import Foundation
import XCTest
@testable import Nux

final class NuxArchiveReaderTests: XCTestCase {
    func testValidStoredAndDeflateArchiveRoundTrip() throws {
        let manifest = Data("{\"hello\":\"world\"}".utf8)
        let repeated = Data(repeating: 0x41, count: 8192)
        let binary = Data((0..<256).map { UInt8($0) })

        let zipData = try NuxTestFixtures.buildZip(entries: [
            .init(path: "manifest.json", data: manifest, deflate: true),
            .init(path: "plan.bin", data: repeated, deflate: true),
            .init(path: "sha256/abc", data: binary, deflate: false),
        ])

        let reader = try NuxArchiveReader(data: zipData)
        XCTAssertEqual(reader.entryPaths, ["manifest.json", "plan.bin", "sha256/abc"])
        XCTAssertEqual(try reader.readEntry(at: "manifest.json"), manifest)
        XCTAssertEqual(try reader.readEntry(at: "plan.bin"), repeated)
        XCTAssertEqual(try reader.readEntry(at: "sha256/abc"), binary)
    }

    func testRejectsZipSlipAbsolutePathsAndBackslashes() throws {
        for badPath in ["../escape.txt", "a/../b", "/etc/passwd", "a\\b", "a//b", "./plan.bin"] {
            let zipData = try NuxTestFixtures.buildZip(entries: [
                .init(path: badPath, data: Data("x".utf8)),
            ])
            XCTAssertThrowsError(try NuxArchiveReader(data: zipData), "Expected rejection for \(badPath)") { error in
                guard case NuxError.invalidArchive = error else {
                    return XCTFail("Expected invalidArchive for \(badPath), got \(error)")
                }
            }
        }
    }

    func testRejectsDuplicateEntriesSymlinksEncryptedAndDataDescriptors() throws {
        // Duplicate entries
        let dupZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("a".utf8)),
            .init(path: "plan.bin", data: Data("b".utf8)),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: dupZip))

        // Symlink POSIX mode (0o120777)
        let symlinkZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "link.txt", data: Data("/etc/passwd".utf8), externalAttrs: 0o120777 << 16),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: symlinkZip))

        // Encrypted entry (bit 0)
        let encryptedZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("x".utf8), flags: 0x0001),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: encryptedZip))

        // Data descriptor entry (bit 3)
        let descriptorZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("x".utf8), flags: 0x0008),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: descriptorZip))

        // Unsupported compression method
        let methodZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("x".utf8), overrideMethod: 14),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: methodZip))
    }

    func testRejectsHeaderDisagreementsGapsTrailingGarbageAndBadCRC() throws {
        // LFH vs CD uncompressed length disagreement
        let mismatchZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("hello".utf8), overrideLfhUncompressedLen: 99),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: mismatchZip))

        // Unindexed gap bytes between local file record and central directory
        let gapZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("hello".utf8), extraTrailingLocalBytes: Data("sneaky".utf8)),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: gapZip))

        // Trailing garbage past EOCD
        let trailingZip = try NuxTestFixtures.buildZip(
            entries: [.init(path: "plan.bin", data: Data("hello".utf8))],
            trailingGarbage: Data("junk".utf8)
        )
        XCTAssertThrowsError(try NuxArchiveReader(data: trailingZip))

        // EOCD comment rejected
        let commentZip = try NuxTestFixtures.buildZip(
            entries: [.init(path: "plan.bin", data: Data("hello".utf8))],
            eocdComment: Data("comment".utf8)
        )
        XCTAssertThrowsError(try NuxArchiveReader(data: commentZip))

        // CRC-32 mismatch rejected on read
        let badCrcZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data("hello".utf8), overrideCrc: 0xDEADBEEF),
        ])
        let reader = try NuxArchiveReader(data: badCrcZip)
        XCTAssertThrowsError(try reader.readEntry(at: "plan.bin"))
    }

    func testRejectsSizeLimitsAndCompressionRatioBomb() throws {
        // Per-entry size cap enforced before decompression
        let smallLimit = NuxArchiveLimits(maxEntries: 16, maxEntryBytes: 128, maxTotalBytes: 256)
        let bigEntryZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "plan.bin", data: Data(repeating: 0x42, count: 200), deflate: true),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: bigEntryZip, limits: smallLimit)) { error in
            guard case NuxError.limitExceeded = error else {
                return XCTFail("Expected limitExceeded, got \(error)")
            }
        }

        // Compression-ratio zip bomb (> 64 KiB highly compressible zeros exceeds 100x ratio)
        let bombPayload = Data(repeating: 0x00, count: 256 * 1024)
        let bombZip = try NuxTestFixtures.buildZip(entries: [
            .init(path: "bomb.bin", data: bombPayload, deflate: true),
        ])
        XCTAssertThrowsError(try NuxArchiveReader(data: bombZip)) { error in
            guard case NuxError.limitExceeded(let what, _, _) = error else {
                return XCTFail("Expected ratio limitExceeded, got \(error)")
            }
            XCTAssertEqual(what, "archive compression ratio")
        }
    }
}
