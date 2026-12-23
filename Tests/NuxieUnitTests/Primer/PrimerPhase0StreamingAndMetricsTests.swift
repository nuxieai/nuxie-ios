import CryptoKit
import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import CoreGraphics
@testable import NuxEngine
@testable import NuxMachine
#endif

final class PrimerPhase0StreamingAndMetricsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-phase0-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Phase0MockURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Phase0MockURLProtocol.self]
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    // MARK: - Chunked HTTP Streaming + Inline SHA-256 in PrimerFiles

    func testPrimerFilesHTTPChunkedStreamingVerifiesInlineSHA256AndCleansUpOnMismatchOrOverflow() async throws {
        let storeDir = tempDir.appendingPathComponent("files", isDirectory: true)
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let files = PrimerFiles(directory: storeDir, session: session)
        let base = URL(string: "https://cdn.phase0.test/assets/")!

        // 1. Matching multi-chunk payload promotes atomically without lingering temp files.
        let payload = Data((0..<(192 * 1_024)).map { UInt8($0 & 0xFF) })
        let expectedSHA = Self.sha256Hex(payload)
        let observedHTTP3 = LockedBox<Bool?>(nil)
        Phase0MockURLProtocol.configure { request, emit in
            if #available(iOS 15.0, macOS 12.0, *) {
                observedHTTP3.set(request.assumesHTTP3Capable)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(payload.count)"]
            )!
            emit.response(response)
            let chunkSize = 48 * 1_024
            var offset = 0
            while offset < payload.count {
                let end = min(offset + chunkSize, payload.count)
                emit.data(payload.subdata(in: offset..<end))
                offset = end
            }
            emit.finish()
        }

        let stored = try await files.ensure(
            key: "media/clip.bin",
            sha256: expectedSHA,
            sizeBytes: payload.count,
            base: base
        )
        XCTAssertEqual(try Data(contentsOf: stored), payload)
        if #available(iOS 15.0, macOS 12.0, *) {
            XCTAssertEqual(observedHTTP3.get(), true)
        }
        let incomingDir = storeDir.appendingPathComponent("incoming", isDirectory: true)
        let leftoverIncoming = (try? FileManager.default.contentsOfDirectory(atPath: incomingDir.path)) ?? []
        XCTAssertTrue(leftoverIncoming.isEmpty, "incoming temp files leaked: \(leftoverIncoming)")

        // 2. Mismatched hash refuses promotion and removes temporary download.
        let wrongSHA = Self.sha256Hex(Data("different-bytes".utf8))
        do {
            _ = try await files.ensure(
                key: "media/clip.bin",
                sha256: wrongSHA,
                sizeBytes: payload.count,
                base: base
            )
            XCTFail("Expected sha256Mismatch for mismatched inline SHA-256")
        } catch let error as BoundedFileVerificationError {
            XCTAssertEqual(error, .sha256Mismatch(expected: wrongSHA, actual: expectedSHA))
        }
        let wrongDestination = await files.place(wrongSHA)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrongDestination.path))
        let afterMismatchIncoming = (try? FileManager.default.contentsOfDirectory(atPath: incomingDir.path)) ?? []
        XCTAssertTrue(afterMismatchIncoming.isEmpty)

        // 3. Size overflow fails before promotion and removes temporary download.
        let smallerClaimedSHA = Self.sha256Hex(Data(payload.prefix(1024)))
        Phase0MockURLProtocol.configure { request, emit in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil // chunked without Content-Length
            )!
            emit.response(response)
            emit.data(Data(repeating: 0xAB, count: 600))
            emit.data(Data(repeating: 0xCD, count: 600))
            emit.finish()
        }
        do {
            _ = try await files.ensure(
                key: "media/overflow.bin",
                sha256: smallerClaimedSHA,
                sizeBytes: 1024,
                base: base
            )
            XCTFail("Expected valueExceedsLimit for oversized chunked stream")
        } catch let error as BoundedHTTPAcquisitionError {
            XCTAssertEqual(error, .valueExceedsLimit(actual: 1200, limit: 1024))
        }
        let overflowDest = await files.place(smallerClaimedSHA)
        XCTAssertFalse(FileManager.default.fileExists(atPath: overflowDest.path))
        let afterOverflowIncoming = (try? FileManager.default.contentsOfDirectory(atPath: incomingDir.path)) ?? []
        XCTAssertTrue(afterOverflowIncoming.isEmpty)

        await files.close()
    }

    func testPrimerFilesEnsureVideoFileHardlinksAndPrunesWithKeepAndCorruption() async throws {
        let storeDir = tempDir.appendingPathComponent("video-files", isDirectory: true)
        let originDir = tempDir.appendingPathComponent("origin", isDirectory: true)
        try FileManager.default.createDirectory(at: originDir, withIntermediateDirectories: true)

        let videoBytes = Data(repeating: 0x5A, count: 64 * 1_024)
        let sha = Self.sha256Hex(videoBytes)
        try videoBytes.write(to: originDir.appendingPathComponent("intro.mp4"))

        let files = PrimerFiles(directory: storeDir, session: .shared)
        let alias = try await files.ensureVideoFile(
            key: "intro.mp4",
            sha256: sha,
            sizeBytes: videoBytes.count,
            base: originDir,
            fileExtension: "mp4"
        )
        let canonical = await files.place(sha)

        XCTAssertEqual(alias.pathExtension, "mp4")
        XCTAssertEqual(alias.lastPathComponent, "\(sha).mp4")
        XCTAssertEqual(try Data(contentsOf: alias), videoBytes)

        // Verify zero-copy hardlink shares the exact inode with `<dir>/sha256/<sha>`.
        let canonicalInode = try FileManager.default.attributesOfItem(atPath: canonical.path)[.systemFileNumber] as? NSNumber
        let aliasInode = try FileManager.default.attributesOfItem(atPath: alias.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(canonicalInode)
        XCTAssertEqual(canonicalInode, aliasInode)

        // Verify copy-fallback alias (different inode with matching bytes/SHA-256) is reused without rewriting.
        let copyAliasURL = storeDir.appendingPathComponent("video/\(sha).mp4", isDirectory: false)
        try FileManager.default.removeItem(at: copyAliasURL)
        try videoBytes.write(to: copyAliasURL, options: .atomic)
        let copiedInodeBefore = try FileManager.default.attributesOfItem(atPath: copyAliasURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(copiedInodeBefore, canonicalInode)
        let reusedAlias = try await files.ensureVideoFile(
            key: "intro.mp4",
            sha256: sha,
            sizeBytes: videoBytes.count,
            base: originDir,
            fileExtension: "mp4"
        )
        let copiedInodeAfter = try FileManager.default.attributesOfItem(atPath: reusedAlias.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(copiedInodeAfter, copiedInodeBefore, "Valid copy-fallback alias must be reused in place")

        // Verify abandoned temporary video hardlinks (`.<sha>.<ext>.<uuid>.tmp`) are cleaned up on prune.
        let abandonedTempAlias = storeDir
            .appendingPathComponent("video/.\(sha).mp4.\(UUID().uuidString).tmp", isDirectory: false)
        try videoBytes.write(to: abandonedTempAlias)
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandonedTempAlias.path))

        // Naming the SHA keeps both canonical file and video hardlink, while pruning abandoned temp aliases.
        let kept = PrimerKeptFiles()
        kept.name([sha])
        await files.keep(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: abandonedTempAlias.path),
            "Abandoned temporary video alias must be pruned"
        )

        // Dropping the SHA prunes both canonical file and video hardlink.
        kept.name([])
        await files.keep(kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: alias.path))

        // Recreate and verify `invalidateIfCorrupt` removes both canonical and video alias.
        let alias2 = try await files.ensureVideoFile(
            key: "intro.mp4",
            sha256: sha,
            sizeBytes: videoBytes.count,
            base: originDir,
            fileExtension: "mov"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: alias2.path))
        try Data("corrupted".utf8).write(to: canonical, options: .atomic)
        await files.invalidateIfCorrupt(sha256: sha)
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: alias2.path))

        await files.close()
    }

    // MARK: - Startup Timing Spans (`PrimerStartupMetrics`)

    func testStartupMetricsCapturesColdAndWarmSpansAndRoundTripsDeterministically() {
        // Cold launch: multiple sync RTTs before paint, shimmer does NOT set warm_cache_shimmer_shown.
        let coldClock = FakeMonotonicClock(nanos: 1_000_000_000)
        let coldTraces = LockedBox<[String]>([])
        let coldMetrics = PrimerStartupMetrics(
            nowUptimeNanos: { coldClock.now() },
            onTrace: { line in coldTraces.mutate { $0.append(line) } }
        )

        coldClock.advance(ms: 2.5)
        coldMetrics.recordCacheHydrated(isWarmCache: false)

        coldClock.advance(ms: 3.0)
        coldMetrics.recordSyncStarted()
        coldClock.advance(ms: 45.0)
        coldMetrics.recordSyncFinished()

        // Second sync round-trip before paint increments count without overwriting first t_sync_finished.
        coldClock.advance(ms: 20.0)
        coldMetrics.recordSyncStarted()
        coldClock.advance(ms: 30.0)
        coldMetrics.recordSyncFinished()

        coldClock.advance(ms: 10.0)
        coldMetrics.recordScreen1Opened()
        coldMetrics.recordShimmerShown() // cold launch shimmer should not flip warm_cache_shimmer_shown

        coldClock.advance(ms: 16.5)
        coldMetrics.recordFirstVblankPainted()

        // Later sync after paint must not increment sync_round_trips_before_paint or overwrite timestamps.
        coldClock.advance(ms: 50.0)
        coldMetrics.recordSyncFinished()
        coldMetrics.recordFirstVblankPainted()

        let coldSnap = coldMetrics.snapshot()
        XCTAssertEqual(coldSnap.t0ConfigureNanos, 1_000_000_000)
        XCTAssertEqual(coldSnap.tCacheHydratedMs ?? -1, 2.5, accuracy: 0.001)
        XCTAssertEqual(coldSnap.tSyncStartedMs ?? -1, 5.5, accuracy: 0.001)
        XCTAssertEqual(coldSnap.tSyncFinishedMs ?? -1, 50.5, accuracy: 0.001)
        XCTAssertEqual(coldSnap.tScreen1OpenedMs ?? -1, 110.5, accuracy: 0.001)
        XCTAssertEqual(coldSnap.tFirstVblankPaintedMs ?? -1, 127.0, accuracy: 0.001)
        XCTAssertFalse(coldSnap.isWarmCache)
        XCTAssertFalse(coldSnap.warmCacheShimmerShown)
        XCTAssertEqual(coldSnap.syncRoundTripsBeforePaint, 2)

        let summaryLine = coldTraces.get().last ?? ""
        XCTAssertTrue(summaryLine.contains("t_first_vblank_painted=127.00ms"))
        XCTAssertTrue(summaryLine.contains("warm_cache=false"))
        XCTAssertTrue(summaryLine.contains("warm_cache_shimmer_shown=false"))
        XCTAssertTrue(summaryLine.contains("sync_round_trips_before_paint=2"))

        // Warm launch: 0 sync RTTs before paint, shimmer before paint flips warm_cache_shimmer_shown.
        let warmClock = FakeMonotonicClock(nanos: 5_000_000_000)
        let warmMetrics = PrimerStartupMetrics(nowUptimeNanos: { warmClock.now() })
        warmClock.advance(ms: 1.0)
        warmMetrics.recordCacheHydrated(isWarmCache: true)
        warmClock.advance(ms: 12.0)
        warmMetrics.recordScreen1Opened()
        warmMetrics.recordShimmerShown()
        warmClock.advance(ms: 16.0)
        warmMetrics.recordFirstVblankPainted()
        warmClock.advance(ms: 60.0)
        warmMetrics.recordSyncStarted()
        warmMetrics.recordSyncFinished()

        let warmSnap = warmMetrics.snapshot()
        XCTAssertTrue(warmSnap.isWarmCache)
        XCTAssertTrue(warmSnap.warmCacheShimmerShown)
        XCTAssertEqual(warmSnap.syncRoundTripsBeforePaint, 0)
        XCTAssertEqual(warmSnap.tFirstVblankPaintedMs ?? -1, 29.0, accuracy: 0.001)

        // Drawable presentedTime (within [screen1Opened, now]) is preferred over callback arrival time,
        // and sync completions finishing AFTER the actual presentation timestamp do not inflate
        // `sync_round_trips_before_paint` even if the main-actor callback runs later.
        let presentedClock = FakeMonotonicClock(nanos: 10_000_000_000)
        let presentedMetrics = PrimerStartupMetrics(nowUptimeNanos: { presentedClock.now() })
        presentedClock.advance(ms: 1.0)
        presentedMetrics.recordCacheHydrated(isWarmCache: true)
        presentedClock.advance(ms: 4.0) // t = 5ms: Screen-1 opens
        presentedMetrics.recordScreen1Opened()
        presentedClock.advance(ms: 5.0) // t = 10ms: first sync completes before 18.5ms paint
        presentedMetrics.recordSyncFinished()
        presentedClock.advance(ms: 10.0) // t = 20ms: second sync completes AFTER 18.5ms paint
        presentedMetrics.recordSyncFinished()
        presentedClock.advance(ms: 5.0) // t = 25ms: delayed callback reports 18.5ms presentation
        presentedMetrics.recordFirstVblankPainted(atUptimeNanos: 10_018_500_000)
        let presentedSnap = presentedMetrics.snapshot()
        XCTAssertEqual(presentedSnap.tFirstVblankPaintedMs ?? -1, 18.5, accuracy: 0.001)
        XCTAssertEqual(
            presentedSnap.syncRoundTripsBeforePaint,
            1,
            "Only sync completions at or before the effective presentation timestamp should be counted"
        )
        XCTAssertEqual(presentedMetrics.retainedSyncTimestampCountForTesting, 0)

        // Verify non-HTTP responses (`invalidResponse`) are excluded from HTTP round-trip counting.
        XCTAssertFalse(NuxieSyncApiError.invalidResponse.receivedHTTPResponse)
        XCTAssertFalse(NuxieSyncApiError.timeout.receivedHTTPResponse)
        XCTAssertFalse(NuxieSyncApiError.transportError("offline").receivedHTTPResponse)
        XCTAssertTrue(NuxieSyncApiError.moved(region: 2, home: SyncEndpoints.staging, message: "moved").receivedHTTPResponse)
        XCTAssertTrue(NuxieSyncApiError.syncGap(taken: 1, message: "gap").receivedHTTPResponse)

        // SDK logging preferences (logLevel / enableConsoleLogging) govern startup metric log output.
        let loggedMessages = LockedBox<[String]>([])
        let customLogger = NuxieLogger { _, message in
            loggedMessages.mutate { $0.append(message) }
        }
        customLogger.configure(logLevel: .info, enableConsoleLogging: false, redactSensitiveData: true)
        let suppressedTrace = LockedBox<[String]>([])
        let silentMetrics = PrimerStartupMetrics(
            nowUptimeNanos: { warmClock.now() },
            logger: customLogger,
            onTrace: { line in suppressedTrace.mutate { $0.append(line) } }
        )
        silentMetrics.recordCacheHydrated(isWarmCache: false)
        XCTAssertTrue(loggedMessages.get().isEmpty, "enableConsoleLogging=false must suppress startup logs")
        XCTAssertEqual(suppressedTrace.get().count, 2, "injected onTrace still captures spans for tests")

        customLogger.configure(logLevel: .warning, enableConsoleLogging: true, redactSensitiveData: true)
        silentMetrics.recordSyncStarted()
        XCTAssertTrue(loggedMessages.get().isEmpty, "logLevel=.warning must suppress .info startup logs")

        customLogger.configure(logLevel: .info, enableConsoleLogging: true, redactSensitiveData: true)
        silentMetrics.recordScreen1Opened()
        XCTAssertEqual(loggedMessages.get().count, 1)
        XCTAssertTrue(loggedMessages.get()[0].contains("t_screen1_opened="))
    }

    func testSyncCoordinatorAndSyncStoreRecordStartupMetricsSpans() async throws {
        let dbURL = tempDir.appendingPathComponent("sync-metrics.db")
        let clock = FakeMonotonicClock(nanos: 2_000_000_000)
        let coldMetrics = PrimerStartupMetrics(nowUptimeNanos: { clock.now() })

        let coldStore = try SyncStore(databaseURL: dbURL, initialDistinctId: "anon_metrics")
        XCTAssertFalse(coldStore.hasWarmHydratedCache)
        clock.advance(ms: 2.0)
        coldMetrics.recordCacheHydrated(isWarmCache: coldStore.hasWarmHydratedCache)

        let mockSession = makeMockSession()
        defer { mockSession.invalidateAndCancel() }
        let syncAttempts = LockedBox<Int>(0)
        Phase0MockURLProtocol.configure { request, emit in
            let attempt = {
                var value = 0
                syncAttempts.mutate {
                    $0 += 1
                    value = $0
                }
                return value
            }()
            if attempt == 1 {
                // First attempt returns 421 Moved so SyncCoordinator retries against the new home;
                // both HTTP responses must be counted as startup round trips.
                let response = HTTPURLResponse(url: request.url!, statusCode: 421, httpVersion: nil, headerFields: nil)!
                let body = #"{"error":"moved","region":2,"home":"https://eu.sdk.nuxie.dev"}"#
                emit.response(response)
                emit.data(Data(body.utf8))
                emit.finish()
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = """
            {"taken":0,"now":"2026-12-18T12:00:00Z","id":"anon_metrics","heard":null,"revision":7,"records":[],"answers":{}}
            """
            emit.response(response)
            emit.data(Data(body.utf8))
            emit.finish()
        }
        let api = NuxieSyncApi(
            apiKey: "pk_test_metrics",
            baseURL: SyncEndpoints.staging,
            urlSession: mockSession
        )
        let coordinator = SyncCoordinator(
            api: api,
            store: coldStore,
            startupMetrics: coldMetrics
        )
        clock.advance(ms: 10.0)
        _ = try await coordinator.sync(open: true)
        await coldStore.close()

        let coldSnap = coldMetrics.snapshot()
        XCTAssertFalse(coldSnap.isWarmCache)
        XCTAssertNotNil(coldSnap.tSyncStartedMs)
        XCTAssertNotNil(coldSnap.tSyncFinishedMs)
        XCTAssertEqual(coldSnap.syncRoundTripsBeforePaint, 2)

        // Reopening the same populated sync.db reports warm hydrated cache.
        let warmStore = try SyncStore(databaseURL: dbURL, initialDistinctId: "anon_metrics")
        XCTAssertTrue(warmStore.hasWarmHydratedCache)
        await warmStore.close()
    }

    func testStartupMetricsBoundsSyncHistoryBeforeAndAfterScreen1Open() {
        let clock = FakeMonotonicClock(nanos: 1_000_000_000)
        let metrics = PrimerStartupMetrics(nowUptimeNanos: { clock.now() })

        // Sessions that never open an experience (macOS / experiencesEnabled == false)
        // must keep O(1) memory while still aggregating pre-open completions.
        for _ in 0..<200 {
            clock.advance(ms: 1.0)
            metrics.recordSyncFinished()
        }
        XCTAssertEqual(metrics.retainedSyncTimestampCountForTesting, 0)
        XCTAssertEqual(metrics.snapshot().syncRoundTripsBeforePaint, 200)

        // Once Screen-1 opens, post-open timestamps are retained in a bounded window.
        clock.advance(ms: 5.0)
        metrics.recordScreen1Opened()
        for _ in 0..<100 {
            clock.advance(ms: 1.0)
            metrics.recordSyncFinished()
        }
        XCTAssertEqual(metrics.retainedSyncTimestampCountForTesting, 64)
        XCTAssertEqual(metrics.snapshot().syncRoundTripsBeforePaint, 300)

        // A sync completing after the effective presentation timestamp is excluded,
        // and completing first paint releases all retained timestamps.
        let paintNanos = clock.now() + 500_000 // +0.5ms
        clock.advance(ms: 2.0)
        metrics.recordSyncFinished()
        clock.advance(ms: 1.0)
        metrics.recordFirstVblankPainted(atUptimeNanos: paintNanos)
        XCTAssertEqual(metrics.retainedSyncTimestampCountForTesting, 0)
        XCTAssertEqual(metrics.snapshot().syncRoundTripsBeforePaint, 300)

        // Post-paint syncs neither grow history nor alter the count.
        clock.advance(ms: 10.0)
        metrics.recordSyncFinished()
        XCTAssertEqual(metrics.retainedSyncTimestampCountForTesting, 0)
        XCTAssertEqual(metrics.snapshot().syncRoundTripsBeforePaint, 300)
    }

    func testSyncCoordinatorExcludesURLCacheHitsFromSyncRoundTrips() async throws {
        let serverHits = LockedBox<Int>(0)
        let server = try LocalHTTPServer { request in
            serverHits.mutate { $0 += 1 }
            if request.path.hasPrefix("/revalidate") {
                if request.headers["if-none-match"] != nil {
                    return LocalHTTPServer.Response(
                        statusCode: 304,
                        headers: [
                            "ETag": "\"v_reval\"",
                            "Cache-Control": "no-cache",
                        ],
                        body: Data()
                    )
                }
                return LocalHTTPServer.Response(
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "ETag": "\"v_reval\"",
                        "Cache-Control": "no-cache",
                    ],
                    body: Data(#"{"tag":"v_reval","experiences":[],"counted_events":[]}"#.utf8)
                )
            }
            return LocalHTTPServer.Response(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/json",
                    "Cache-Control": "public, max-age=3600",
                ],
                body: Data(#"{"tag":"v_cache","experiences":[],"counted_events":[]}"#.utf8)
            )
        }
        defer { server.stop() }

        let cache = URLCache(memoryCapacity: 4_000_000, diskCapacity: 0)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = cache
        config.requestCachePolicy = .useProtocolCachePolicy
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let api = NuxieSyncApi(
            apiKey: "pk_test_cache_metrics",
            baseURL: server.baseURL,
            urlSession: session
        )

        // 1. First fetch hits the loopback HTTP server (.networkLoad) and populates URLCache.
        let store1 = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("cache-metrics-1.db"),
            initialDistinctId: "anon_cache_1"
        )
        let clock1 = FakeMonotonicClock(nanos: 3_000_000_000)
        let metrics1 = PrimerStartupMetrics(nowUptimeNanos: { clock1.now() })
        let coordinator1 = SyncCoordinator(api: api, store: store1, startupMetrics: metrics1)
        clock1.advance(ms: 5.0)
        let published1 = try await coordinator1.fetchPublished(onlyIfEmpty: false)
        await store1.close()

        XCTAssertEqual(published1?.tag, "v_cache")
        XCTAssertEqual(serverHits.get(), 1)
        XCTAssertEqual(metrics1.snapshot().syncRoundTripsBeforePaint, 1)
        XCTAssertNotNil(metrics1.snapshot().tSyncStartedMs)
        XCTAssertNotNil(metrics1.snapshot().tSyncFinishedMs)

        // 2. Second fetch against the same URLCache is served purely from .localCache;
        //    no server hit occurs and no sync round trip is recorded.
        let store2 = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("cache-metrics-2.db"),
            initialDistinctId: "anon_cache_2"
        )
        let clock2 = FakeMonotonicClock(nanos: 4_000_000_000)
        let metrics2 = PrimerStartupMetrics(nowUptimeNanos: { clock2.now() })
        let coordinator2 = SyncCoordinator(api: api, store: store2, startupMetrics: metrics2)
        clock2.advance(ms: 5.0)
        let published2 = try await coordinator2.fetchPublished(onlyIfEmpty: false)
        await store2.close()

        XCTAssertEqual(published2?.tag, "v_cache")
        XCTAssertEqual(serverHits.get(), 1, "Second /v1/published request should be served from URLCache")
        XCTAssertEqual(
            metrics2.snapshot().syncRoundTripsBeforePaint,
            0,
            "Pure URLCache hits must not increment sync_round_trips_before_paint"
        )
        XCTAssertNil(metrics2.snapshot().tSyncStartedMs)
        XCTAssertNil(metrics2.snapshot().tSyncFinishedMs)

        // 3. Conditional 304 revalidation (Cache-Control: no-cache + ETag) touches the network
        //    ([.localCache, .networkLoad]) and MUST still count as a network round trip.
        let revalApi = NuxieSyncApi(
            apiKey: "pk_test_cache_metrics",
            baseURL: server.baseURL.appendingPathComponent("revalidate"),
            urlSession: session
        )
        let store3 = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("cache-metrics-3.db"),
            initialDistinctId: "anon_cache_3"
        )
        let clock3 = FakeMonotonicClock(nanos: 5_000_000_000)
        let metrics3 = PrimerStartupMetrics(nowUptimeNanos: { clock3.now() })
        let coordinator3 = SyncCoordinator(api: revalApi, store: store3, startupMetrics: metrics3)
        clock3.advance(ms: 5.0)
        _ = try await coordinator3.fetchPublished(onlyIfEmpty: false) // 200 OK (network)
        clock3.advance(ms: 10.0)
        _ = try await coordinator3.fetchPublished(onlyIfEmpty: false) // 304 Not Modified (network revalidation)
        await store3.close()

        XCTAssertEqual(serverHits.get(), 3)
        XCTAssertEqual(
            metrics3.snapshot().syncRoundTripsBeforePaint,
            2,
            "Conditional 304 revalidation must count as a network round trip"
        )
    }

    func testStartupMetricsPreservesEarliestSyncStartAndCountsRedirectedTransactions() async throws {
        // 1. Earliest confirmed network start timestamp is preserved when a cacheable
        //    GET started before a POST and completes over the network afterward.
        let clock = FakeMonotonicClock(nanos: 1_000_000_000)
        let metrics = PrimerStartupMetrics(nowUptimeNanos: { clock.now() })
        clock.advance(ms: 2.0)
        let earlyGetStart = clock.now() // t = 2.0ms
        clock.advance(ms: 3.0) // t = 5.0ms: POST /v1/sync records start immediately
        metrics.recordSyncStarted()
        XCTAssertEqual(metrics.snapshot().tSyncStartedMs ?? -1, 5.0, accuracy: 0.001)
        clock.advance(ms: 15.0) // t = 20.0ms: GET /v1/published confirms network round trip
        metrics.recordSyncStarted(atUptimeNanos: earlyGetStart)
        metrics.recordSyncFinished(count: 1)
        XCTAssertEqual(metrics.snapshot().tSyncStartedMs ?? -1, 2.0, accuracy: 0.001)

        // 2. A 302 redirect followed by a 200 OK counts both network HTTP transactions.
        let redirectServer = try LocalHTTPServer { request in
            if request.path == "/v1/published" {
                return LocalHTTPServer.Response(
                    statusCode: 302,
                    headers: ["Location": "/final/v1/published"],
                    body: Data()
                )
            }
            return LocalHTTPServer.Response(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"tag":"v_redirect","experiences":[],"counted_events":[]}"#.utf8)
            )
        }
        defer { redirectServer.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let api = NuxieSyncApi(
            apiKey: "pk_test_redirect_metrics",
            baseURL: redirectServer.baseURL,
            urlSession: session
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("redirect-metrics.db"),
            initialDistinctId: "anon_redirect"
        )
        let redirectMetrics = PrimerStartupMetrics()
        let coordinator = SyncCoordinator(api: api, store: store, startupMetrics: redirectMetrics)
        let published = try await coordinator.fetchPublished(onlyIfEmpty: false)
        await store.close()

        XCTAssertEqual(published?.tag, "v_redirect")
        XCTAssertEqual(
            redirectMetrics.snapshot().syncRoundTripsBeforePaint,
            2,
            "302 redirect + 200 response must count both HTTP network transactions"
        )
    }

    // MARK: - Direct Video File URL & Single-Pass Shader Verification (iOS NuxMachine)

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    @MainActor
    func testPrimerByteSourceDirectVideoFileURLAndSinglePassShaderVerification() async throws {
        let originDir = tempDir.appendingPathComponent("origin-pub", isDirectory: true)
        let filesDir = tempDir.appendingPathComponent("device-files", isDirectory: true)
        try FileManager.default.createDirectory(at: originDir, withIntermediateDirectories: true)

        let mp4Bytes = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x70, 0x34, 0x32])
        let movBytes = Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74, 0x20, 0x20])
        let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let shaderBytes = Data("RSTB-single-pass-verified-shader".utf8)
        let badVideoBytes = Data("not-video".utf8)

        try mp4Bytes.write(to: originDir.appendingPathComponent("v.mp4"))
        try movBytes.write(to: originDir.appendingPathComponent("v.mov"))
        try imageBytes.write(to: originDir.appendingPathComponent("hero.png"))
        try shaderBytes.write(to: originDir.appendingPathComponent("fx.rstb"))
        try badVideoBytes.write(to: originDir.appendingPathComponent("bad.mp4"))

        let manifestJSON = """
        {
          "schema": "nuxie.nux-publication.v1",
          "experienceId": "exp_phase0",
          "experienceVersionId": "ver_1",
          "versionNumber": 1,
          "environment": "test",
          "appPlatformId": "ios",
          "buildId": "build_1",
          "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
          "assets": [
            {"path": "assets/intro.mp4", "kind": "video", "key": "v.mp4", "sha256": "\(Self.sha256Hex(mp4Bytes))", "sizeBytes": \(mp4Bytes.count), "contentType": "video/mp4"},
            {"path": "assets/clip", "kind": "video", "key": "v.mov", "sha256": "\(Self.sha256Hex(movBytes))", "sizeBytes": \(movBytes.count), "contentType": "video/quicktime"},
            {"path": "assets/hero.png", "kind": "image", "key": "hero.png", "sha256": "\(Self.sha256Hex(imageBytes))", "sizeBytes": \(imageBytes.count), "contentType": "image/png"},
            {"path": "shaders/fx.wgsl", "kind": "shader", "key": "fx.rstb", "sha256": "\(Self.sha256Hex(shaderBytes))", "sizeBytes": \(shaderBytes.count), "contentType": "application/octet-stream"},
            {"path": "assets/bad.mp4", "kind": "video", "key": "bad.mp4", "sha256": "\(Self.sha256Hex(badVideoBytes))", "sizeBytes": \(badVideoBytes.count), "contentType": "text/plain"}
          ]
        }
        """
        let publication = try JSONDecoder().decode(PrimerPublication.self, from: Data(manifestJSON.utf8))
        let files = PrimerFiles(directory: filesDir, session: .shared)
        var asks: [Bool] = []
        let source = PrimerByteSource(publication: publication, base: originDir, files: files) { asks.append($0) }

        // Video with extension returns `.mp4` hardlink URL directly.
        let mp4URL = try await source.fileURL(for: "assets/intro.mp4")
        let unwrappedMP4 = try XCTUnwrap(mp4URL)
        XCTAssertEqual(unwrappedMP4.pathExtension, "mp4")
        XCTAssertEqual(try Data(contentsOf: unwrappedMP4), mp4Bytes)

        // Extensionless video infers `.mov` from `video/quicktime`.
        let movURL = try await source.fileURL(for: "assets/clip")
        let unwrappedMOV = try XCTUnwrap(movURL)
        XCTAssertEqual(unwrappedMOV.pathExtension, "mov")
        XCTAssertEqual(try Data(contentsOf: unwrappedMOV), movBytes)

        // Non-video asset returns `nil` without firing `asking`.
        let imageURL = try await source.fileURL(for: "assets/hero.png")
        XCTAssertNil(imageURL)
        XCTAssertEqual(asks, [true, false, true, false])

        // Unsupported video MIME type fails closed without firing `asking`.
        do {
            _ = try await source.fileURL(for: "assets/bad.mp4")
            XCTFail("Expected unsupportedMediaType")
        } catch let error as NuxMachineByteSourceFault {
            XCTAssertEqual(error, .unsupportedMediaType(path: "assets/bad.mp4", contentType: "text/plain"))
        }
        XCTAssertEqual(asks, [true, false, true, false])

        // Single-pass shader verification still detects same-length on-disk tampering.
        let loadedShader = try await source.shaderBytes(for: "shaders/fx.wgsl")
        XCTAssertEqual(loadedShader, shaderBytes)
        let cachedShader = await files.place(Self.sha256Hex(shaderBytes))
        var tampered = shaderBytes
        tampered[0] ^= 0xFF
        try tampered.write(to: cachedShader, options: .atomic)
        do {
            _ = try await source.shaderBytes(for: "shaders/fx.wgsl")
            XCTFail("Expected integrityMismatch on tampered cached shader")
        } catch let error as NuxMachineByteSourceFault {
            XCTAssertEqual(error, .integrityMismatch(path: "shaders/fx.wgsl"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cachedShader.path))

        await files.close()
    }

    func testVideoPlaybackDirectFileURLDecodesWithoutCreatingTempCopyAndPreservesCachedFile() async throws {
        let fixtureRoot = try locateVideoCaptionsFixture()
        let mp4RelativeKey = "assets/sha256/927dea0603713eb68586b050cb640b9379952753b0b6d60b17395b321a0f3b41.mp4"
        let mp4SourceURL = fixtureRoot.appendingPathComponent(mp4RelativeKey)
        let mp4Bytes = try Data(contentsOf: mp4SourceURL)
        let mp4SHA = Self.sha256Hex(mp4Bytes)

        let runtime = try await NuxieNativeRuntime.openEmptySurface(
            width: 390,
            height: 844,
            assets: [
                .video(
                    name: "assets/clip.mp4",
                    bytes: Data(),
                    sourceKey: "assets/clip.mp4",
                    contentType: "video/mp4",
                    width: 64,
                    height: 32
                )
            ],
            artboardIndex: 0,
            player: .defaultScene,
            pixelWidth: 390,
            pixelHeight: 844
        )
        do {
            // Acquire the cached direct file URL via PrimerByteSource (hardlinked `.mp4`, zero RAM copy).
            let filesDir = tempDir.appendingPathComponent("video-playback-cache", isDirectory: true)
            let manifestJSON = """
            {
              "schema": "nuxie.nux-publication.v1",
              "experienceId": "exp_video_direct",
              "experienceVersionId": "ver_1",
              "versionNumber": 1,
              "environment": "test",
              "appPlatformId": "ios",
              "buildId": "build_1",
              "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
              "assets": [
                {"path": "assets/clip.mp4", "kind": "video", "key": "\(mp4RelativeKey)",
                 "sha256": "\(mp4SHA)", "sizeBytes": \(mp4Bytes.count), "contentType": "video/mp4"}
              ]
            }
            """
            let publication = try JSONDecoder().decode(PrimerPublication.self, from: Data(manifestJSON.utf8))
            let files = PrimerFiles(directory: filesDir, session: .shared)
            let byteSource = PrimerByteSource(publication: publication, base: fixtureRoot, files: files, asking: { _ in })
            let maybeDirectFileURL = try await byteSource.fileURL(for: "assets/clip.mp4")
            let directFileURL = try XCTUnwrap(maybeDirectFileURL)

            let pool = await MainActor.run {
                ExperienceVideoDecoderPool(budget: { ExperienceVideoDecoderPool.productionBudget })
            }

            // 1. Direct file URL path: zero TempMediaFile copy, AVURLAsset reads cached hardlink directly.
            let directPlayback = await MainActor.run {
                NuxMachineVideoPlayback(
                    runtime: runtime,
                    sources: [
                        NuxMachineVideoSource(
                            assetID: 0,
                            path: "assets/clip.mp4",
                            bytes: nil,
                            fileURL: directFileURL
                        )
                    ],
                    viewport: CGRect(x: 0, y: 0, width: 390, height: 844),
                    decoderPool: pool,
                    onNeedsFrame: {}
                )
            }
            let directPrepared = try await directPlayback.prepareSourceForTesting(assetID: 0, contentType: "video/mp4")
            XCTAssertEqual(directPrepared.assetURL.standardizedFileURL, directFileURL.standardizedFileURL)
            XCTAssertGreaterThan(directPrepared.duration, 0)
            XCTAssertGreaterThan(directPrepared.decodeCost, 0)
            XCTAssertFalse(directPrepared.usedTempFile)
            let directStats = await MainActor.run { directPlayback.stats }
            XCTAssertEqual(directStats.activeTempFileURLs, [], "Direct file URL playback must not create TempMediaFile copies")

            await MainActor.run { directPlayback.close() }
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directFileURL.path),
                "Closing playback must not delete the caller-owned cached video hardlink"
            )

            // 2. Fallback in-memory bytes path still creates/cleans up TempMediaFile,
            //    and upgrading via `updateSource(fileURL:)` cleans up the old temp copy.
            let needsFrameCount = LockedBox<Int>(0)
            let fallbackPlayback = await MainActor.run {
                NuxMachineVideoPlayback(
                    runtime: runtime,
                    sources: [
                        NuxMachineVideoSource(
                            assetID: 0,
                            path: "assets/clip.mp4",
                            bytes: mp4Bytes,
                            fileURL: nil
                        )
                    ],
                    viewport: CGRect(x: 0, y: 0, width: 390, height: 844),
                    decoderPool: pool,
                    onNeedsFrame: { needsFrameCount.mutate { $0 += 1 } }
                )
            }
            let bytesPrepared = try await fallbackPlayback.prepareSourceForTesting(assetID: 0, contentType: "video/mp4")
            XCTAssertTrue(bytesPrepared.usedTempFile)
            let fallbackTempURLs = await MainActor.run { fallbackPlayback.stats.activeTempFileURLs }
            XCTAssertEqual(fallbackTempURLs.count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fallbackTempURLs[0].path))

            await MainActor.run {
                fallbackPlayback.updateSource(path: "assets/clip.mp4", bytes: nil, fileURL: directFileURL, failed: false)
            }
            XCTAssertGreaterThanOrEqual(needsFrameCount.get(), 1)
            let afterUpgradeTempURLs = await MainActor.run { fallbackPlayback.stats.activeTempFileURLs }
            XCTAssertEqual(afterUpgradeTempURLs, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackTempURLs[0].path))

            let upgradedPrepared = try await fallbackPlayback.prepareSourceForTesting(assetID: 0, contentType: "video/mp4")
            XCTAssertFalse(upgradedPrepared.usedTempFile)
            XCTAssertEqual(upgradedPrepared.assetURL.standardizedFileURL, directFileURL.standardizedFileURL)

            await MainActor.run { fallbackPlayback.close() }
            XCTAssertTrue(FileManager.default.fileExists(atPath: directFileURL.path))
            await files.close()
            try await runtime.close()
        } catch {
            try? await runtime.close()
            throw error
        }
    }

    private func locateVideoCaptionsFixture() throws -> URL {
        if let bundleURL = Bundle(for: Self.self).url(
            forResource: "video-captions",
            withExtension: nil,
            subdirectory: "Fixtures"
        ) {
            return bundleURL
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidate = repoRoot.appendingPathComponent("Tests/ExperienceRuntimeHostApp/Fixtures/video-captions", isDirectory: true)
        let sentinel = candidate.appendingPathComponent("assets/sha256/927dea0603713eb68586b050cb640b9379952753b0b6d60b17395b321a0f3b41.mp4")
        guard FileManager.default.fileExists(atPath: sentinel.path) else {
            throw XCTSkip("video-captions fixture not found in bundle or workspace")
        }
        return candidate
    }
    #endif
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.withLock { body(&value) }
    }
}

private final class FakeMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64

    init(nanos: UInt64) {
        self.nanos = nanos
    }

    func now() -> UInt64 {
        lock.withLock { nanos }
    }

    func advance(ms: Double) {
        lock.withLock {
            nanos += UInt64((ms * 1_000_000.0).rounded())
        }
    }
}

private final class Phase0MockURLProtocol: URLProtocol, @unchecked Sendable {
    struct Emitter: @unchecked Sendable {
        fileprivate let proto: Phase0MockURLProtocol

        func response(_ response: HTTPURLResponse, cacheStoragePolicy: URLCache.StoragePolicy = .notAllowed) {
            proto.sendResponse(response, cacheStoragePolicy: cacheStoragePolicy)
        }

        func data(_ data: Data) {
            proto.sendData(data)
        }

        func finish() {
            proto.finishLoading()
        }
    }

    typealias Handler = @Sendable (URLRequest, Emitter) -> Void

    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?

    private let stateLock = NSLock()
    private var stopped = false

    static func configure(_ handler: @escaping Handler) {
        lock.withLock { self.handler = handler }
    }

    static func reset() {
        lock.withLock { handler = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let req = request
        DispatchQueue.global().async { [self] in
            current(req, Emitter(proto: self))
        }
    }

    override func stopLoading() {
        stateLock.withLock { stopped = true }
    }

    fileprivate func sendResponse(
        _ response: HTTPURLResponse,
        cacheStoragePolicy: URLCache.StoragePolicy = .notAllowed
    ) {
        guard !stateLock.withLock({ stopped }) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: cacheStoragePolicy)
    }

    fileprivate func sendData(_ data: Data) {
        guard !stateLock.withLock({ stopped }) else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    fileprivate func finishLoading() {
        guard !stateLock.withLock({ stopped }) else { return }
        client?.urlProtocolDidFinishLoading(self)
    }
}
