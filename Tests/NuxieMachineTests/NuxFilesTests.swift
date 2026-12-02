#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import Nuxie
import XCTest

/// The stored files of Nux Experiences: each fetched once from its key under
/// the base, checked against the SHA-256 and length the publication names,
/// and written under its SHA-256. The oracle is `CryptoKit.SHA256` of the
/// bytes each test writes.
final class NuxFilesTests: XCTestCase {
    private var folder: URL!
    private var source: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        source = folder.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("sha256"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func files() -> NuxFiles {
        NuxFiles(directory: folder.appendingPathComponent("device", isDirectory: true), session: .shared)
    }

    /// Writes `data` at `key` under the source folder.
    private func put(_ data: Data, at key: String) throws {
        let file = source.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    func testMatchingBytesAreWrittenUnderTheirHash() async throws {
        let data = Data("the plan".utf8)
        try put(data, at: "plan.bin")
        let store = files()
        let place = try await store.ensure(key: "plan.bin", sha256: hex(data), sizeBytes: data.count, base: source)
        XCTAssertEqual(place.lastPathComponent, hex(data))
        XCTAssertEqual(try Data(contentsOf: place), data)
    }

    func testWrongHashIsRefusedAndNothingIsWritten() async throws {
        let data = Data("the plan".utf8)
        try put(data, at: "plan.bin")
        let store = files()
        let claimed = hex(Data("other bytes".utf8))
        do {
            _ = try await store.ensure(key: "plan.bin", sha256: claimed, sizeBytes: data.count, base: source)
            XCTFail("bytes whose hash does not match were kept")
        } catch {}
        let place = await store.place(claimed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.path))
    }

    func testWrongLengthIsRefusedAndNothingIsWritten() async throws {
        let data = Data("the plan".utf8)
        try put(data, at: "plan.bin")
        let store = files()
        do {
            _ = try await store.ensure(key: "plan.bin", sha256: hex(data), sizeBytes: data.count - 1, base: source)
            XCTFail("bytes of the wrong length were kept")
        } catch {}
        let place = await store.place(hex(data))
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.path))
    }

    func testAFileAlreadyThereIsNotFetchedAgain() async throws {
        let data = Data("a picture".utf8)
        try put(data, at: "sha256/one")
        let store = files()
        _ = try await store.ensure(key: "sha256/one", sha256: hex(data), sizeBytes: data.count, base: source)
        // The source is gone; the second ask is answered from the device.
        try FileManager.default.removeItem(at: source.appendingPathComponent("sha256/one"))
        let place = try await store.ensure(key: "sha256/one", sha256: hex(data), sizeBytes: data.count, base: source)
        XCTAssertEqual(try Data(contentsOf: place), data)
    }

    func testKeysThatLeaveTheBaseAreRefused() {
        let base = URL(string: "https://assets.example.com/nux/")!
        for key in ["../plan.bin", "a/../../b", "/plan.bin", "", "a//b", "./a", "https://elsewhere/x", "a b"] {
            XCTAssertThrowsError(try NuxFiles.resolve(key: key, under: base), key) { error in
                XCTAssertEqual(error as? NuxFileFault, .unsafeKey(key))
            }
        }
        XCTAssertEqual(try NuxFiles.resolve(key: "sha256/ab-c_d.e~f", under: base).absoluteString,
                       "https://assets.example.com/nux/sha256/ab-c_d.e~f")
    }

    func testABaseOfAnotherSchemeIsRefused() {
        let base = URL(string: "ftp://assets.example.com/")!
        XCTAssertThrowsError(try NuxFiles.resolve(key: "plan.bin", under: base)) { error in
            XCTAssertEqual(error as? NuxFileFault, .unsupportedBase("ftp://assets.example.com/"))
        }
    }

    func testKeepRemovesOnlyFilesNoListedPublicationNames() async throws {
        let kept = Data("kept".utf8), dropped = Data("dropped".utf8)
        try put(kept, at: "k")
        try put(dropped, at: "d")
        let store = files()
        let keptPlace = try await store.ensure(key: "k", sha256: hex(kept), sizeBytes: kept.count, base: source)
        let droppedPlace = try await store.ensure(key: "d", sha256: hex(dropped), sizeBytes: dropped.count, base: source)
        await store.keep([hex(kept)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptPlace.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: droppedPlace.path))
    }
}
#endif
