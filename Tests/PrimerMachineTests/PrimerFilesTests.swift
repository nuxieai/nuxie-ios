#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import Nuxie
import PrimerMachine
import XCTest

/// The stored files of Nux Experiences: each fetched once from its key under
/// the base, checked against the SHA-256 and length the publication names,
/// and written under its SHA-256. The oracle is `CryptoKit.SHA256` of the
/// bytes each test writes.
final class PrimerFilesTests: XCTestCase {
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

    private func files() -> PrimerFiles {
        PrimerFiles(directory: folder.appendingPathComponent("device", isDirectory: true), session: .shared)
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
            XCTAssertThrowsError(try PrimerFiles.resolve(key: key, under: base), key) { error in
                XCTAssertEqual(error as? PrimerFileFault, .unsafeKey(key))
            }
        }
        XCTAssertEqual(try PrimerFiles.resolve(key: "sha256/ab-c_d.e~f", under: base).absoluteString,
                       "https://assets.example.com/nux/sha256/ab-c_d.e~f")
    }

    func testABaseOfAnotherSchemeIsRefused() {
        let base = URL(string: "ftp://assets.example.com/")!
        XCTAssertThrowsError(try PrimerFiles.resolve(key: "plan.bin", under: base)) { error in
            XCTAssertEqual(error as? PrimerFileFault, .unsupportedBase("ftp://assets.example.com/"))
        }
    }

    func testKeepRemovesOnlyFilesNoListedPublicationNames() async throws {
        let kept = Data("kept".utf8), dropped = Data("dropped".utf8)
        try put(kept, at: "k")
        try put(dropped, at: "d")
        let store = files()
        let keptPlace = try await store.ensure(key: "k", sha256: hex(kept), sizeBytes: kept.count, base: source)
        let droppedPlace = try await store.ensure(key: "d", sha256: hex(dropped), sizeBytes: dropped.count, base: source)
        let named = PrimerKeptFiles()
        named.name([hex(kept)])
        await store.keep(named)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptPlace.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: droppedPlace.path))
    }

    /// A picture a page's session asks for is told to the record that owns
    /// the page as the ask begins and as it ends, its bytes read by then, so
    /// the record is not over while the fetch runs. A path the publication
    /// has no asset for asks for nothing.
    @MainActor
    func testAPagesAskIsToldAsItBeginsAndAsItEnds() async throws {
        let picture = Data("a picture".utf8)
        try put(picture, at: "pictures/a.png")
        let publication = try JSONDecoder().decode(PrimerPublication.self, from: Data("""
            {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_1", "experienceVersionId": "ver_1",
             "versionNumber": 1, "environment": "test", "appPlatformId": "app_1", "buildId": "build_1",
             "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
             "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
             "assets": [{"path": "a.png", "kind": "image", "key": "pictures/a.png", "sha256": "\(hex(picture))",
                         "sizeBytes": \(picture.count), "contentType": "image/png"}]}
            """.utf8))
        let heard = Heard()
        let pictures = PrimerByteSource(publication: publication, base: source, files: files()) { heard.asks.append($0) }
        let bytes = try await pictures.bytes(for: "a.png")
        XCTAssertEqual(bytes, picture)
        XCTAssertEqual(heard.asks, [true, false], "the ask was not told as it began and as it ended")
        _ = try? await pictures.bytes(for: "missing.png")
        XCTAssertEqual(heard.asks, [true, false], "a path with no asset was told as an ask")
    }

    private func makePublication(assetsJSON: String) throws -> PrimerPublication {
        try JSONDecoder().decode(PrimerPublication.self, from: Data("""
            {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_1", "experienceVersionId": "ver_1",
             "versionNumber": 1, "environment": "test", "appPlatformId": "app_1", "buildId": "build_1",
             "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
             "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
             "assets": [\(assetsJSON)]}
            """.utf8))
    }

    @MainActor
    func testShaderBytesReturnsVerifiedBytesForPublishedShader() async throws {
        let shader = Data("RSTB-mock-shader-payload".utf8)
        let mixedCaseShader = Data("RSTB-mixed-case-content-type".utf8)
        try put(shader, at: "shaders/paint.rstb")
        try put(mixedCaseShader, at: "shaders/effect.rstb")
        let publication = try makePublication(assetsJSON: """
            {"path": "shaders/paint.wgsl", "kind": "shader", "key": "shaders/paint.rstb",
             "sha256": "\(hex(shader))", "sizeBytes": \(shader.count), "contentType": "application/octet-stream"},
            {"path": "shaders/effect.wgsl", "kind": "shader", "key": "shaders/effect.rstb",
             "sha256": "\(hex(mixedCaseShader))", "sizeBytes": \(mixedCaseShader.count),
             "contentType": "Application/Octet-Stream"}
            """)
        let heard = Heard()
        let byteSource = PrimerByteSource(publication: publication, base: source, files: files()) { heard.asks.append($0) }

        let paintBytes = try await byteSource.shaderBytes(for: "shaders/paint.wgsl")
        XCTAssertEqual(paintBytes, shader)
        let effectBytes = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
        XCTAssertEqual(effectBytes, mixedCaseShader)
        XCTAssertEqual(heard.asks, [true, false, true, false])
    }

    @MainActor
    func testShaderBytesRejectsMissingWrongKindAndWrongContentTypeWithoutAsking() async throws {
        let payload = Data("not-a-verified-shader".utf8)
        try put(payload, at: "assets/payload.bin")
        let publication = try makePublication(assetsJSON: """
            {"path": "assets/hero.png", "kind": "image", "key": "assets/payload.bin",
             "sha256": "\(hex(payload))", "sizeBytes": \(payload.count), "contentType": "application/octet-stream"},
            {"path": "scripts/main.luau", "kind": "script", "key": "assets/payload.bin",
             "sha256": "\(hex(payload))", "sizeBytes": \(payload.count), "contentType": "application/octet-stream"},
            {"path": "shaders/text.wgsl", "kind": "shader", "key": "assets/payload.bin",
             "sha256": "\(hex(payload))", "sizeBytes": \(payload.count), "contentType": "text/plain"}
            """)
        let heard = Heard()
        let byteSource = PrimerByteSource(publication: publication, base: source, files: files()) { heard.asks.append($0) }

        do {
            _ = try await byteSource.shaderBytes(for: "shaders/missing.wgsl")
            XCTFail("expected noFile for unlisted shader path")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .noFile("shaders/missing.wgsl"))
        }

        do {
            _ = try await byteSource.shaderBytes(for: "assets/hero.png")
            XCTFail("expected unexpectedAssetKind for image asset")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .unexpectedAssetKind(path: "assets/hero.png", expected: "shader", actual: "image"))
        }

        do {
            _ = try await byteSource.shaderBytes(for: "scripts/main.luau")
            XCTFail("expected unexpectedAssetKind for script asset")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .unexpectedAssetKind(path: "scripts/main.luau", expected: "shader", actual: "script"))
        }

        do {
            _ = try await byteSource.shaderBytes(for: "shaders/text.wgsl")
            XCTFail("expected unsupportedMediaType for text/plain shader asset")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .unsupportedMediaType(path: "shaders/text.wgsl", contentType: "text/plain"))
        }

        XCTAssertEqual(heard.asks, [], "rejected shader metadata must not fire download asks")
    }

    @MainActor
    func testShaderBytesFailsClosedWhenCachedFileOnDiskIsTampered() async throws {
        let shader = Data("RSTB-original-verified-shader-bytes".utf8)
        let sha = hex(shader)
        try put(shader, at: "shaders/effect.rstb")
        let publication = try makePublication(assetsJSON: """
            {"path": "shaders/effect.wgsl", "kind": "shader", "key": "shaders/effect.rstb",
             "sha256": "\(sha)", "sizeBytes": \(shader.count), "contentType": "application/octet-stream"}
            """)
        let store = files()
        let heard = Heard()
        let byteSource = PrimerByteSource(publication: publication, base: source, files: store) { heard.asks.append($0) }

        // Populate the on-disk content-addressed store first.
        let initial = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
        XCTAssertEqual(initial, shader)
        let cachedFile = await store.place(sha)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedFile.path))

        // 1. Same-length byte tampering on `<dir>/sha256/<hex>`.
        var sameLengthTampered = shader
        sameLengthTampered[0] ^= 0xFF
        try sameLengthTampered.write(to: cachedFile, options: .atomic)
        do {
            _ = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
            XCTFail("expected integrityMismatch for same-length tampered cached shader")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .integrityMismatch(path: "shaders/effect.wgsl"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedFile.path),
                       "corrupt cached shader must be invalidated so retries can refetch")

        // Retry refetches and verifies a fresh copy from `source`.
        let recovered = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
        XCTAssertEqual(recovered, shader)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedFile.path))

        // 2. Truncated cached file on disk.
        try Data(shader.prefix(shader.count - 1)).write(to: cachedFile, options: .atomic)
        do {
            _ = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
            XCTFail("expected integrityMismatch for truncated cached shader")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .integrityMismatch(path: "shaders/effect.wgsl"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedFile.path))

        // 3. Enlarged cached file on disk.
        var enlargedTampered = shader
        enlargedTampered.append(0x42)
        try FileManager.default.createDirectory(at: cachedFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try enlargedTampered.write(to: cachedFile, options: .atomic)
        do {
            _ = try await byteSource.shaderBytes(for: "shaders/effect.wgsl")
            XCTFail("expected integrityMismatch for enlarged cached shader")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .integrityMismatch(path: "shaders/effect.wgsl"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedFile.path))

        XCTAssertEqual(heard.asks, [true, false, true, false, true, false, true, false, true, false],
                       "asking must remain balanced across succeeding and failing shader reads")
    }

    @MainActor
    func testShaderBytesManifestSizeMismatchRejectsWithoutEvictingValidCachedFile() async throws {
        let shader = Data("RSTB-valid-shared-cached-shader".utf8)
        let sha = hex(shader)
        try put(shader, at: "shaders/shared.rstb")
        let validPublication = try makePublication(assetsJSON: """
            {"path": "shaders/shared.wgsl", "kind": "shader", "key": "shaders/shared.rstb",
             "sha256": "\(sha)", "sizeBytes": \(shader.count), "contentType": "application/octet-stream"}
            """)
        let mismatchedSizePublication = try makePublication(assetsJSON: """
            {"path": "shaders/shared.wgsl", "kind": "shader", "key": "shaders/shared.rstb",
             "sha256": "\(sha)", "sizeBytes": \(shader.count - 4), "contentType": "application/octet-stream"}
            """)
        let store = files()
        let validSource = PrimerByteSource(publication: validPublication, base: source, files: store, asking: { _ in })
        let mismatchedSource = PrimerByteSource(publication: mismatchedSizePublication, base: source, files: store,
                                                asking: { _ in })

        let loaded = try await validSource.shaderBytes(for: "shaders/shared.wgsl")
        XCTAssertEqual(loaded, shader)
        let cachedFile = await store.place(sha)
        // Remove origin so subsequent valid reads prove the shared cache entry was preserved offline.
        try FileManager.default.removeItem(at: source.appendingPathComponent("shaders/shared.rstb"))

        do {
            _ = try await mismatchedSource.shaderBytes(for: "shaders/shared.wgsl")
            XCTFail("expected integrityMismatch when manifest sizeBytes disagrees with cached file")
        } catch let error as PrimerMachineByteSourceFault {
            XCTAssertEqual(error, .integrityMismatch(path: "shaders/shared.wgsl"))
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedFile.path),
                      "manifest size mismatch must not evict a valid content-addressed file")
        let offlineLoaded = try await validSource.shaderBytes(for: "shaders/shared.wgsl")
        XCTAssertEqual(offlineLoaded, shader)
    }

    @MainActor
    private final class Heard {
        var asks: [Bool] = []
    }

    /// A prune asked for before a file was named, and run after, leaves it:
    /// it reads what is named as it runs. Here the prune is asked for while
    /// nothing is named, and the file is fetched and named before it runs.
    func testAPruneLeavesAFileNamedAfterItWasAskedFor() async throws {
        let data = Data("a newly listed plan".utf8)
        try put(data, at: "plan.bin")
        let store = files()
        let named = PrimerKeptFiles()
        // The prune is asked for now, with nothing named...
        let prune = { await store.keep(named) }
        // ...and before it runs a listing names the plan and fetches it.
        named.name([hex(data)])
        let place = try await store.ensure(key: "plan.bin", sha256: hex(data), sizeBytes: data.count, base: source)
        await prune()
        XCTAssertTrue(FileManager.default.fileExists(atPath: place.path), "a prune removed a file named since")
    }

    /// Closing the files stops a fetch under way, whose request is stopped
    /// rather than left running, and refuses a fetch asked for after.
    func testClosingStopsAFetchUnderWayAndRefusesTheNext() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NeverAnswers.self]
        let store = PrimerFiles(directory: folder.appendingPathComponent("device", isDirectory: true),
                             session: URLSession(configuration: configuration))
        let base = try XCTUnwrap(URL(string: "https://\(NeverAnswers.host)/"))
        let asked = expectation(description: "the request was made")
        let stopped = expectation(description: "the request was stopped")
        NeverAnswers.heard.expect(asked: asked, stopped: stopped)
        let fetch = Task {
            try await store.ensure(key: "plan.bin", sha256: String(repeating: "0", count: 64), sizeBytes: 8,
                                   base: base)
        }
        await fulfillment(of: [asked], timeout: 10)
        await store.close()
        await fulfillment(of: [stopped], timeout: 10)
        if case .success = await fetch.result { XCTFail("a fetch under way finished after the files closed") }
        do {
            _ = try await store.ensure(key: "views.bin", sha256: String(repeating: "1", count: 64), sizeBytes: 8,
                                       base: base)
            XCTFail("a fetch began after the files closed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// One fetch serves every ask for a file. It runs on while any ask still
    /// waits for it; once the last ask is cancelled, its request is
    /// stopped, and the next ask makes a request of its own.
    func testAFetchNoAskWaitsForIsStoppedAndTheNextAskFetchesAfresh() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NeverAnswers.self]
        let store = PrimerFiles(directory: folder.appendingPathComponent("device", isDirectory: true),
                             session: URLSession(configuration: configuration))
        let base = try XCTUnwrap(URL(string: "https://\(NeverAnswers.host)/"))
        let sha = String(repeating: "2", count: 64)
        let ask = { Task { try await store.ensure(key: "plan.bin", sha256: sha, sizeBytes: 8, base: base) } }

        let asked = expectation(description: "the request was made")
        let stoppedEarly = expectation(description: "the request was stopped while an ask still waited")
        stoppedEarly.isInverted = true
        NeverAnswers.heard.expect(asked: asked, stopped: stoppedEarly)
        let first = ask()
        await fulfillment(of: [asked], timeout: 10)
        let second = ask()
        // Long enough for the second ask to join the fetch under way.
        try await Task.sleep(nanoseconds: 500_000_000)
        first.cancel()
        await fulfillment(of: [stoppedEarly], timeout: 1)

        let stopped = expectation(description: "the request was stopped")
        let askedAgain = expectation(description: "the next ask made a request")
        askedAgain.isInverted = true
        NeverAnswers.heard.expect(asked: askedAgain, stopped: stopped)
        second.cancel()
        await fulfillment(of: [stopped], timeout: 10)
        if case .success = await first.result { XCTFail("a stopped fetch finished") }
        if case .success = await second.result { XCTFail("a stopped fetch finished") }
        await fulfillment(of: [askedAgain], timeout: 0.2)

        let fresh = expectation(description: "the next ask made a request of its own")
        let closed = expectation(description: "closing stopped the fresh request")
        NeverAnswers.heard.expect(asked: fresh, stopped: closed)
        let third = ask()
        await fulfillment(of: [fresh], timeout: 10)
        await store.close()
        await fulfillment(of: [closed], timeout: 10)
        _ = await third.result
    }

    /// A fetch the device could not make for want of a connection throws
    /// the transport's `URLError` itself, which a page's recovery reads as
    /// no connection.
    func testAFetchWithNoConnectionThrowsTheTransportsError() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NoConnection.self]
        let store = PrimerFiles(directory: folder.appendingPathComponent("device", isDirectory: true),
                             session: URLSession(configuration: configuration))
        let base = try XCTUnwrap(URL(string: "https://\(NoConnection.host)/"))
        do {
            _ = try await store.ensure(key: "plan.bin", sha256: String(repeating: "0", count: 64), sizeBytes: 8,
                                       base: base)
            XCTFail("a fetch with no connection was kept")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet, "\(error)")
        }
    }
}

/// A server the device cannot reach: each request fails as with no
/// connection.
private final class NoConnection: URLProtocol {
    static let host = "no-connection.pr-files.test"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

/// A server that takes each request and never answers it, and says when a
/// request is made and when it is stopped.
private final class NeverAnswers: URLProtocol {
    static let host = "never-answers.pr-files.test"
    static let heard = Heard()

    final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: XCTestExpectation?
        private var stopped: XCTestExpectation?

        func expect(asked: XCTestExpectation, stopped: XCTestExpectation) {
            lock.lock()
            self.asked = asked
            self.stopped = stopped
            lock.unlock()
        }

        func ask() {
            lock.lock()
            let asked = asked
            self.asked = nil
            lock.unlock()
            asked?.fulfill()
        }

        func stop() {
            lock.lock()
            let stopped = stopped
            self.stopped = nil
            lock.unlock()
            stopped?.fulfill()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.heard.ask() }
    override func stopLoading() { Self.heard.stop() }
}
#endif
