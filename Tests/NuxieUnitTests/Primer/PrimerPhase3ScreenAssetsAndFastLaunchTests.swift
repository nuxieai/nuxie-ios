import CryptoKit
import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
@testable import NuxEngine
import Metal
import QuartzCore
import UIKit
#endif

/// iOS PR 3.4 + UNIV-8801 cross-SDK fast-launch contract tests covering:
/// 1. Shared `NuxMachinePlanHandle` single-decode reuse across cloud & standalone sessions
/// 2. Compiler-derived `nux_machine_start_entry_requires_server_answers` classification
///    (client-ready, server-gated counted, assigned experiment, mixed per-event entries)
/// 3. Client-ready warm-cache fast-launch with 0 blocking sync waits & 0 shimmer
/// 4. Server-gated fail-closed on timeout/503, late live-answer admission, unassigned `assigned()`,
///    counted-event reconciliation barrier, and unacknowledged prior `Said::Start` reconciliation
/// 5. Per-screen asset scoping (`nux_machine_scene_screen_assets`) excluding Screen-2 `.glb`/font/photo
///    from Screen-1 Tier-0 sync reads and blocking readiness while preserving original global ordinals
///    and `Presentation::in_scene()` (`custom`) transitions.
final class PrimerPhase3ScreenAssetsAndFastLaunchTests: XCTestCase {
    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    private static let devSeed = Data(repeating: 0x42, count: 32)
    private static let testDevTrustRoots: [PrimerPinnedPublicKey] = PrimerTrustRoots.keys(for: .development)

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-p3-4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private static func fixturesRoot() -> URL {
        repoRoot().appendingPathComponent("fixtures")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func dataFromHex(_ hex: String) throws -> Data {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else {
            throw NSError(domain: "HexDecode", code: 1, userInfo: [NSLocalizedDescriptionKey: "Odd hex length"])
        }
        var data = Data(capacity: chars.count / 2)
        var idx = 0
        while idx < chars.count {
            let pair = String(chars[idx..<(idx + 2)])
            guard let byte = UInt8(pair, radix: 16) else {
                throw NSError(domain: "HexDecode", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid hex byte \(pair)"])
            }
            data.append(byte)
            idx += 2
        }
        return data
    }

    private static func loadVectorsRoot() throws -> [String: Any] {
        let url = fixturesRoot().appendingPathComponent("sdk/fast-launch/fast-launch-vectors.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func loadPlanData(named key: String, from root: [String: Any]) throws -> (data: Data, spec: [String: Any]) {
        let plans = try XCTUnwrap(root["plans"] as? [String: Any])
        let spec = try XCTUnwrap(plans[key] as? [String: Any], "Missing plan vector \(key)")
        let relPath = try XCTUnwrap(spec["planPath"] as? String)
        let expectedSha = try XCTUnwrap(spec["planSha256"] as? String)
        let expectedSize = try XCTUnwrap(spec["planSizeBytes"] as? Int)
        let data = try Data(contentsOf: fixturesRoot().appendingPathComponent(relPath))
        XCTAssertEqual(data.count, expectedSize, "Size mismatch for \(relPath)")
        XCTAssertEqual(sha256Hex(data), expectedSha, "SHA-256 mismatch for \(relPath)")
        return (data, spec)
    }

    private static func signedExperience(
        experienceId: String,
        versionId: String = "ver_1",
        planBytes: Data,
        assets: [(path: String, kind: String, key: String, contentType: String, bytes: Data)] = [],
        environment: String = "test"
    ) throws -> SyncPublishedExperience {
        let planSha = sha256Hex(planBytes)
        let assetObjects: [[String: Any]] = assets.map { asset in
            [
                "path": asset.path,
                "kind": asset.kind,
                "key": asset.key,
                "sha256": sha256Hex(asset.bytes),
                "sizeBytes": asset.bytes.count,
                "contentType": asset.contentType,
            ]
        }
        let manifestObject: [String: Any] = [
            "schema": "nuxie.nux-publication.v1",
            "experienceId": experienceId,
            "experienceVersionId": versionId,
            "versionNumber": 1,
            "environment": environment,
            "appPlatformId": "app_ios_test",
            "buildId": "bld_1",
            "plan": [
                "key": "plans/\(experienceId)/plan.bin",
                "sha256": planSha,
                "sizeBytes": planBytes.count,
            ],
            "assets": assetObjects,
        ]
        let manifestBytes = try JSONSerialization.data(
            withJSONObject: manifestObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let manifestSha = PrimerBundleSignatureVerifier.sha256Hex(manifestBytes)
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: devSeed)
        let signingInput = PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: manifestBytes)
        let sig = try privateKey.signature(for: signingInput)
        return SyncPublishedExperience(
            experience: experienceId,
            version: versionId,
            manifestBytesBase64: manifestBytes.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: manifestSha,
                signatures: [
                    PrimerSignatureEntry(
                        algorithm: "ed25519",
                        keyId: testOnlyDevKeyId,
                        signedAt: "2026-12-19T00:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
    }

    // MARK: - 0. Cross-Platform Vector Integrity (runs on both iOS and macOS)

    func testSharedFastLaunchFixtureDigestsAndWireAnswersAreWellFormed() throws {
        let root = try Self.loadVectorsRoot()
        XCTAssertEqual(root["suite"] as? String, "sdk/fast-launch")
        XCTAssertEqual(root["issue"] as? String, "UNIV-8801")
        XCTAssertEqual(root["planFormatVersion"] as? Int, 33)

        for key in ["clientReady", "serverGatedCounted", "assignedExperiment", "mixedEntries", "perScreenAssets"] {
            _ = try Self.loadPlanData(named: key, from: root)
        }

        let wireAnswers = try XCTUnwrap(root["wireAnswers"] as? [String: String])
        let emptyHeld = try Self.dataFromHex(try XCTUnwrap(wireAnswers["currentEmptyHeldHex"]))
        let assignedSleep = try Self.dataFromHex(try XCTUnwrap(wireAnswers["currentAssignedSleepHex"]))
        XCTAssertEqual(String(decoding: emptyHeld.prefix(4), as: UTF8.self), "PRMC")
        XCTAssertEqual(String(decoding: assignedSleep.prefix(4), as: UTF8.self), "PRMC")

        // Verify every per-screen-assets binary file matches its recorded digest and size,
        // and that all 6 content-addressed files have pairwise-distinct SHA-256 digests so
        // real content-addressed caches (iOS PrimerFiles / Android store) isolate Screen 1 vs 2.
        let (_, perScreenSpec) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let globalAssets = try XCTUnwrap(perScreenSpec["globalAssets"] as? [[String: Any]])
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        var seenAssetShas = Set<String>()
        for asset in globalAssets {
            guard let expectedSha = asset["sha256"] as? String,
                  let expectedSize = asset["sizeBytes"] as? Int,
                  let relPath = asset["path"] as? String else {
                continue
            }
            let fileBytes = try Data(contentsOf: assetsBase.appendingPathComponent(relPath))
            XCTAssertEqual(fileBytes.count, expectedSize, relPath)
            XCTAssertEqual(Self.sha256Hex(fileBytes), expectedSha, relPath)
            XCTAssertTrue(seenAssetShas.insert(expectedSha).inserted, "Asset \(relPath) must have a unique SHA-256")
        }
        XCTAssertEqual(seenAssetShas.count, 6)
    }

    func testStartupMetricsBlockingSyncWaitReconcilesAgainstPresentedTimestamp() {
        let clock = P34LockedBox<UInt64>(1_000_000_000)
        let metrics = PrimerStartupMetrics(nowUptimeNanos: { clock.get() })
        metrics.recordCacheHydrated(isWarmCache: true)

        // Wait #1 recorded before Screen-1 opens (t = 5ms) MUST count.
        clock.set(1_005_000_000)
        metrics.recordBlockingSyncWait()
        XCTAssertEqual(metrics.snapshot().blockingSyncWaitsBeforePaint, 1)

        // Screen 1 opens at t = 10ms, actually presents at t = 16ms, but a second
        // experience queues a blocking sync wait at t = 20ms before Metal's async
        // `addPresentedHandler` callback arrives at t = 25ms.
        clock.set(1_010_000_000)
        metrics.recordScreen1Opened()
        clock.set(1_020_000_000)
        metrics.recordBlockingSyncWait()
        XCTAssertEqual(metrics.snapshot().blockingSyncWaitsBeforePaint, 2)

        clock.set(1_025_000_000)
        metrics.recordFirstVblankPainted(atUptimeNanos: 1_016_000_000)
        XCTAssertEqual(
            metrics.snapshot().blockingSyncWaitsBeforePaint,
            1,
            "Blocking wait at t=20ms after presentation at t=16ms must be excluded once addPresentedHandler reconciles"
        )

        // Subsequent waits after paint are ignored.
        clock.set(1_030_000_000)
        metrics.recordBlockingSyncWait()
        XCTAssertEqual(metrics.snapshot().blockingSyncWaitsBeforePaint, 1)
    }

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)

    // MARK: - 1. Shared NuxMachinePlanHandle & Compiler-Derived Entry Server Classification

    func testSharedPlanHandleReusesDecodedPlanAndMatchesAllFixtureVectors() throws {
        let root = try Self.loadVectorsRoot()

        for key in ["clientReady", "serverGatedCounted", "assignedExperiment", "mixedEntries", "perScreenAssets"] {
            let (planBytes, spec) = try Self.loadPlanData(named: key, from: root)
            let expectedStarts = try XCTUnwrap(spec["starts"] as? [[String: Any]])

            let planHandle = try NuxMachinePlanHandle(plan: planBytes)
            XCTAssertEqual(try planHandle.startCount(), expectedStarts.count, key)
            let planStarts = try planHandle.startEvents()
            XCTAssertEqual(planStarts.count, expectedStarts.count, key)

            let cloudSession = try planHandle.openSession()
            let standaloneSession = try planHandle.openStandaloneSession()
            XCTAssertEqual(cloudSession.planName, planHandle.planName, key)
            XCTAssertEqual(standaloneSession.planName, planHandle.planName, key)

            for expected in expectedStarts {
                let idx = try XCTUnwrap(expected["index"] as? Int)
                let event = try XCTUnwrap(expected["event"] as? String)
                let requires = try XCTUnwrap(expected["requiresServerAnswers"] as? Bool)

                XCTAssertEqual(planStarts[idx].event, event, "\(key)[\(idx)]")
                XCTAssertEqual(planStarts[idx].place, .client, "\(key)[\(idx)]")
                XCTAssertEqual(planStarts[idx].requiresServerAnswers, requires, "\(key)[\(idx)] plan handle")
                XCTAssertEqual(
                    try planHandle.startEntryRequiresServerAnswers(at: idx),
                    requires,
                    "\(key)[\(idx)] plan_start_entry_requires_server_answers"
                )
                XCTAssertEqual(
                    try cloudSession.startEntryRequiresServerAnswers(at: idx),
                    requires,
                    "\(key)[\(idx)] session_start_entry_requires_server_answers"
                )
                XCTAssertEqual(
                    try cloudSession.startEventRequiresServerAnswers(for: event),
                    requires,
                    "\(key)[\(event)] startEventRequiresServerAnswers"
                )
            }

            // Out-of-range indices and unknown events fail closed cleanly.
            XCTAssertThrowsError(try planHandle.startEntryRequiresServerAnswers(at: expectedStarts.count)) { error in
                XCTAssertEqual(error as? NuxMachineError, .outOfRange)
            }
            XCTAssertThrowsError(try cloudSession.startEntryRequiresServerAnswers(at: -1)) { error in
                XCTAssertEqual(error as? NuxMachineError, .outOfRange)
            }
            XCTAssertTrue(
                try cloudSession.startEventRequiresServerAnswers(for: "nonexistent_event"),
                "Unknown events must fail closed to server-gated"
            )
        }

        // Verify sessions opened from a NuxMachinePlanHandle outlive the handle safely.
        let (clientPlanBytes, _) = try Self.loadPlanData(named: "clientReady", from: root)
        let survivingCloud: NuxMachineSession
        let survivingStandalone: NuxMachineSession
        do {
            let scopedHandle = try NuxMachinePlanHandle(plan: clientPlanBytes)
            survivingCloud = try scopedHandle.openSession()
            survivingStandalone = try scopedHandle.openStandaloneSession()
        }
        _ = try survivingCloud.online(true, now: 1_000)
        _ = try survivingStandalone.online(true, now: 1_000)
        _ = try survivingCloud.start(event: "opened", now: 1_000)
        _ = try survivingStandalone.start(event: "opened", now: 1_000)
        XCTAssertEqual(try survivingCloud.presented().map(\.route), ["welcome"])
        XCTAssertEqual(try survivingStandalone.presented().map(\.route), ["welcome"])

        // Invalid plan bytes are refused cleanly by NuxMachinePlanHandle.
        XCTAssertThrowsError(try NuxMachinePlanHandle(plan: Data("not-a-plan".utf8))) { error in
            guard case NuxMachineError.refused = error else {
                return XCTFail("Expected NuxMachineError.refused, got \(error)")
            }
        }
    }

    // MARK: - 2. Client-Ready Warm Launch (Default PrimerHost, Zero Blocking Sync Waits)

    @MainActor
    func testDefaultPrimerHostClientReadyWarmLaunchStartsImmediatelyWithZeroBlockingSyncWaits() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "clientReady", from: root)
        let planSha = Self.sha256Hex(planBytes)

        let entry = try Self.signedExperience(experienceId: "exp_fast_client_ready", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-fast-cr-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let storagePath = tempDir.appendingPathComponent("fast-client-ready", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_fast_cr"
        try await seedWarmCache(
            storagePath: storagePath,
            apiKey: apiKey,
            endpoint: endpoint,
            distinctId: "anon_fast_cr",
            published: published,
            etag: "\"tag-fast-cr-1\"",
            planSha: planSha,
            planBytes: planBytes
        )

        // Hold `/v1/sync` open indefinitely while using a 10s askWait and DEFAULT PrimerHost()
        // (NO custom launchStartPolicy override — pure compiler-derived ABI classification!).
        let holdSync = P34Gate()
        let api = P34MockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                await holdSync.wait()
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            }
        )

        let metrics = PrimerStartupMetrics()
        let presenting = UIViewController()
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 10.0)
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }
        overrides.startupMetrics = metrics

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(2.5)
        while host.recordsExecuted == 0, Date() < deadline {
            if host.recordsStarted == 0 {
                await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
            }
            if host.recordsExecuted > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let elapsed = Date().timeIntervalSince(startedAt)

        XCTAssertEqual(host.recordsStarted, 1, "Compiler-classified client-ready warm launch must start immediately")
        XCTAssertEqual(host.recordsExecuted, 1, "Compiler-classified client-ready warm launch must execute past handoff")
        XCTAssertLessThan(elapsed, 2.5, "Client-ready warm launch must not stall on 10s launchAskWait")
        let snapshot = metrics.snapshot()
        XCTAssertEqual(snapshot.blockingSyncWaitsBeforePaint, 0, "Client-ready warm launch must record 0 blocking sync waits")
        XCTAssertFalse(snapshot.warmCacheShimmerShown)

        await holdSync.open()
        await core.shutdown()
    }

    // MARK: - 3. Server-Dependent Entry: Fail-Closed on Timeout/503 + Late Live Answer Admission

    @MainActor
    func testDefaultPrimerHostServerDependentEntryFailsClosedOnTimeoutAnd503ThenAdmitsLateAnswer() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "serverGatedCounted", from: root)
        let planSha = Self.sha256Hex(planBytes)
        let wireAnswers = try XCTUnwrap(root["wireAnswers"] as? [String: String])
        let liveAnswerHex = try XCTUnwrap(wireAnswers["currentEmptyHeldHex"])

        let entry = try Self.signedExperience(experienceId: "exp_fast_server_counted", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-fast-sg-1",
            experiences: [entry],
            countedEvents: ["promo_seen"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let storagePath = tempDir.appendingPathComponent("fast-server-counted", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_fast_sg"
        try await seedWarmCache(
            storagePath: storagePath,
            apiKey: apiKey,
            endpoint: endpoint,
            distinctId: "anon_fast_sg",
            published: published,
            etag: "\"tag-fast-sg-1\"",
            planSha: planSha,
            planBytes: planBytes
        )

        let failSync = P34LockedBox<Bool>(true)
        let api = P34MockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                if failSync.get() {
                    throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "offline/503")
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 2,
                    records: [],
                    answers: ["exp_fast_server_counted": SyncPlanAnswer(plan: planSha, answer: liveAnswerHex)],
                    published: nil
                )
            }
        )

        let metrics = PrimerStartupMetrics()
        let presenting = UIViewController()
        // Default PrimerHost() (NO classifier override) with short askWait = 0.05s!
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 0.05)
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = true
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }
        overrides.startupMetrics = metrics

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let hydrateDeadline = Date().addingTimeInterval(2.5)
        while metrics.snapshot().blockingSyncWaitsBeforePaint == 0, Date() < hydrateDeadline {
            await host.offer(PrimerEvent(name: "promo_seen", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if metrics.snapshot().blockingSyncWaitsBeforePaint > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        // Wait well past 0.05s askWait while sync is failing with 503.
        try await Task.sleep(nanoseconds: 180_000_000)

        XCTAssertEqual(
            host.recordsStarted,
            0,
            "Compiler-classified server-gated entry MUST fail closed past askWait timeout & 503"
        )
        XCTAssertGreaterThanOrEqual(
            metrics.snapshot().blockingSyncWaitsBeforePaint,
            1,
            "Blocked server-gated start must record blocking sync wait"
        )

        // Restore connectivity -> live answer arrives -> deferred server-gated start fires!
        failSync.set(false)
        _ = try await core.syncCoordinator.sync(open: true)

        let deadline = Date().addingTimeInterval(3.0)
        while host.recordsStarted == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(host.recordsStarted, 1, "Deferred server-gated entry must start once live answer arrives")

        await core.shutdown()
    }

    // MARK: - 4. Mixed Entries: Per-Event Client-Ready vs Server-Gated

    @MainActor
    func testMixedEntriesPlanGatesServerEventWhileClientEventStartsImmediately() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "mixedEntries", from: root)
        let planSha = Self.sha256Hex(planBytes)

        let entry = try Self.signedExperience(experienceId: "exp_fast_mixed", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-fast-mixed-1",
            experiences: [entry],
            countedEvents: ["promo_open"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        // Sub-case A: server-gated `promo_open` stays fail-closed while sync is stalled.
        let storageA = tempDir.appendingPathComponent("fast-mixed-server", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKeyA = "pk_test_fast_mixed_a"
        try await seedWarmCache(
            storagePath: storageA,
            apiKey: apiKeyA,
            endpoint: endpoint,
            distinctId: "anon_mixed_a",
            published: published,
            etag: "\"tag-fast-mixed-1\"",
            planSha: planSha,
            planBytes: planBytes
        )

        let holdA = P34Gate()
        let apiA = P34MockSyncApi(apiKey: apiKeyA) { req, _ in
            await holdA.wait()
            return SyncResponse(taken: req.items.last?.n ?? 0, now: Date(), id: req.person.id, heard: Date(), revision: 1, records: [], answers: [:])
        }
        let metricsA = PrimerStartupMetrics()
        let presentingA = UIViewController()
        let hostA = PrimerHost(presentingFrom: { presentingA }, askWait: 0.05)
        let configA = NuxieConfiguration(apiKey: apiKeyA)
        configA.environment = .development
        configA.experiencesEnabled = true
        configA.testingOverrides.customStoragePath = storageA
        configA.testingOverrides.suppressBackgroundWork = true
        configA.nuxExperiences = hostA
        var overridesA = NuxieCoreOverrides()
        overridesA.api = apiA
        overridesA.prewarmGfx = { true }
        overridesA.startupMetrics = metricsA
        let coreA = try NuxieCore(configuration: NuxieSetupConfiguration(from: configA), featureInfo: FeatureInfo(), overrides: overridesA)
        coreA.start()
        let deadlineA = Date().addingTimeInterval(2.5)
        while metricsA.snapshot().blockingSyncWaitsBeforePaint == 0, Date() < deadlineA {
            await hostA.offer(PrimerEvent(name: "promo_open", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if metricsA.snapshot().blockingSyncWaitsBeforePaint > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertGreaterThanOrEqual(
            metricsA.snapshot().blockingSyncWaitsBeforePaint,
            1,
            "Server-dependent `promo_open` must hydrate, match, and actively block behind sync"
        )
        XCTAssertEqual(hostA.recordsStarted, 0, "Server-dependent `promo_open` entry must fail closed while sync is stalled")
        XCTAssertEqual(hostA.recordsExecuted, 0)
        await holdA.open()
        await coreA.shutdown()

        // Sub-case B: client-ready `quick_open` on the SAME plan launches immediately with 0 blocking waits!
        let storageB = tempDir.appendingPathComponent("fast-mixed-client", isDirectory: true)
        let apiKeyB = "pk_test_fast_mixed_b"
        try await seedWarmCache(
            storagePath: storageB,
            apiKey: apiKeyB,
            endpoint: endpoint,
            distinctId: "anon_mixed_b",
            published: published,
            etag: "\"tag-fast-mixed-1\"",
            planSha: planSha,
            planBytes: planBytes
        )
        let holdB = P34Gate()
        let apiB = P34MockSyncApi(apiKey: apiKeyB) { req, _ in
            await holdB.wait()
            return SyncResponse(taken: req.items.last?.n ?? 0, now: Date(), id: req.person.id, heard: Date(), revision: 1, records: [], answers: [:])
        }
        let metricsB = PrimerStartupMetrics()
        let presentingB = UIViewController()
        let hostB = PrimerHost(presentingFrom: { presentingB }, askWait: 10.0)
        let configB = NuxieConfiguration(apiKey: apiKeyB)
        configB.environment = .development
        configB.experiencesEnabled = true
        configB.testingOverrides.customStoragePath = storageB
        configB.testingOverrides.suppressBackgroundWork = false
        configB.nuxExperiences = hostB
        var overridesB = NuxieCoreOverrides()
        overridesB.api = apiB
        overridesB.prewarmGfx = { true }
        overridesB.startupMetrics = metricsB
        let coreB = try NuxieCore(configuration: NuxieSetupConfiguration(from: configB), featureInfo: FeatureInfo(), overrides: overridesB)
        coreB.start()
        let deadlineB = Date().addingTimeInterval(3.0)
        var offeredB = false
        while hostB.recordsExecuted == 0, Date() < deadlineB {
            if !offeredB || hostB.recordsStarted == 0 {
                await hostB.offer(PrimerEvent(name: "quick_open", at: Date().addingTimeInterval(1), values: [:], person: 1))
                offeredB = true
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        // Keep `/v1/sync` stalled for 100ms more to confirm `quick_open` cleared handoff
        // and executed `presenter.start` once without aborting or spin-looping.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            hostB.recordsExecuted,
            1,
            "Client-ready `quick_open` entry on a mixed plan must clear handoff and execute immediately while sync is stalled"
        )
        XCTAssertEqual(hostB.recordsStarted, 1, "Client-ready `quick_open` entry must start once without spin-looping")
        XCTAssertEqual(metricsB.snapshot().blockingSyncWaitsBeforePaint, 0)
        await holdB.open()
        await coreB.shutdown()
    }

    // MARK: - 5. Unassigned assigned() Experiment Read Fails Closed Until Server Assignment Arrives

    @MainActor
    func testUnassignedExperimentReadFailsClosedUntilServerAssignmentArrives() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "assignedExperiment", from: root)
        let wireAnswers = try XCTUnwrap(root["wireAnswers"] as? [String: String])
        let emptyHeldData = try Self.dataFromHex(try XCTUnwrap(wireAnswers["currentEmptyHeldHex"]))
        let assignedSleepData = try Self.dataFromHex(try XCTUnwrap(wireAnswers["currentAssignedSleepHex"]))

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        XCTAssertTrue(
            try planHandle.startEntryRequiresServerAnswers(at: 0),
            "assigned() experiment entry must require server answers"
        )

        // Case A: Server returns a live Answer omitting the unassigned `assigned("headline")` read ->
        // machine keeps `pending(headline) == true` and presents NOTHING (fail-closed!).
        let unassignedSession = try planHandle.openSession()
        _ = try unassignedSession.online(true, now: 1_000)
        _ = try unassignedSession.clear(true, now: 1_000)
        _ = try unassignedSession.answer(emptyHeldData)
        _ = try unassignedSession.presence(here: true, now: 1_000)
        _ = try unassignedSession.start(event: "opened", now: 1_000)
        XCTAssertEqual(
            try unassignedSession.presented().map(\.route),
            [],
            "Unassigned assigned() read omitted from server Answer must NOT present the experiment screen"
        )

        // Case B: Server returns Answer carrying the real assignment ("sleep") ->
        // `not pending(headline)` holds immediately and presents `"welcome"`!
        let assignedSession = try planHandle.openSession()
        _ = try assignedSession.online(true, now: 1_000)
        _ = try assignedSession.clear(true, now: 1_000)
        _ = try assignedSession.answer(assignedSleepData)
        _ = try assignedSession.presence(here: true, now: 1_000)
        _ = try assignedSession.start(event: "opened", now: 1_000)
        XCTAssertEqual(
            try assignedSession.presented().map(\.route),
            ["welcome"],
            "Once server supplies assigned(\"headline\") = \"sleep\", the experiment screen must present"
        )

        // Case C: Real PrimerHost with offline/503 sync never even starts the assigned-experiment entry.
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_fast_assigned", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-fast-assigned-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let storagePath = tempDir.appendingPathComponent("fast-assigned", isDirectory: true)
        let endpoint = URL(string: "https://sdk.nuxie.dev")!
        let apiKey = "pk_test_fast_assigned"
        try await seedWarmCache(
            storagePath: storagePath,
            apiKey: apiKey,
            endpoint: endpoint,
            distinctId: "anon_fast_assigned",
            published: published,
            etag: "\"tag-fast-assigned-1\"",
            planSha: planSha,
            planBytes: planBytes
        )
        let api = P34MockSyncApi(apiKey: apiKey) { _, _ in
            throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "offline")
        }
        let metricsC = PrimerStartupMetrics()
        let presenting = UIViewController()
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 0.05)
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = true
        config.nuxExperiences = host
        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }
        overrides.startupMetrics = metricsC
        let core = try NuxieCore(configuration: NuxieSetupConfiguration(from: config), featureInfo: FeatureInfo(), overrides: overrides)
        core.start()
        let deadlineC = Date().addingTimeInterval(2.5)
        while metricsC.snapshot().blockingSyncWaitsBeforePaint == 0, Date() < deadlineC {
            await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if metricsC.snapshot().blockingSyncWaitsBeforePaint > 0 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertGreaterThanOrEqual(
            metricsC.snapshot().blockingSyncWaitsBeforePaint,
            1,
            "Assigned experiment entry must hydrate, match, and actively block behind sync when offline"
        )
        XCTAssertEqual(host.recordsStarted, 0, "Assigned experiment entry must stay fail-closed when offline")
        XCTAssertEqual(host.recordsExecuted, 0)
        await core.shutdown()
    }

    // MARK: - 6. Counted-Event Reconciliation Barrier Holds Server-Gated Start Until Reconciled Sync Completes

    @MainActor
    func testCountedEventReconciliationBarrierHoldsServerGatedStartUntilFollowUpSyncFinishes() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "serverGatedCounted", from: root)
        let planSha = Self.sha256Hex(planBytes)
        let wireAnswers = try XCTUnwrap(root["wireAnswers"] as? [String: String])
        let liveAnswerHex = try XCTUnwrap(wireAnswers["currentEmptyHeldHex"])

        let entry = try Self.signedExperience(experienceId: "exp_reconcile_barrier", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-reconcile-1",
            experiences: [entry],
            countedEvents: ["promo_seen"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let inlineBlob = SyncInlineBlob(
            encoding: "gzip",
            rawSizeBytes: planBytes.count,
            dataBase64: try planBytes.gzipped().base64EncodedString()
        )

        let syncNumber = P34LockedBox<Int>(0)
        let secondSyncEntered = P34Gate()
        let releaseSecondSync = P34Gate()
        let api = P34MockSyncApi(
            apiKey: "pk_test_reconcile_barrier",
            syncHandler: { request, _ in
                let call = syncNumber.mutate { n -> Int in
                    n += 1
                    return n
                }
                if call == 1 {
                    // First bootstrap sync delivers catalog (`counted_events: ["promo_seen"]`),
                    // inline plan, and pre-reconciliation answers -> promotes the queued `promo_seen`
                    // edge event into the Sync outbox and triggers follow-up stateful sync #2!
                    return SyncResponse(
                        taken: request.items.last?.n ?? 0,
                        now: Date(),
                        id: request.person.id,
                        heard: Date(),
                        revision: 1,
                        records: [],
                        answers: ["exp_reconcile_barrier": SyncPlanAnswer(plan: planSha, answer: liveAnswerHex)],
                        published: published,
                        assetBaseUrl: "https://cdn.nuxie.dev",
                        blobs: [planSha: inlineBlob]
                    )
                }
                await secondSyncEntered.open()
                await releaseSecondSync.wait()
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 2,
                    records: [],
                    answers: ["exp_reconcile_barrier": SyncPlanAnswer(plan: planSha, answer: liveAnswerHex)],
                    published: nil
                )
            }
        )

        let storagePath = tempDir.appendingPathComponent("reconcile-barrier", isDirectory: true)
        let presenting = UIViewController()
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 0.05)
        let config = NuxieConfiguration(apiKey: "pk_test_reconcile_barrier")
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = true
        config.nuxExperiences = host

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        // Enqueue an unclassified `promo_seen` event BEFORE first sync so Sync #1 promotes it
        // as a counted event and sets `hasPendingReconciledSync == true` while Sync #2 is held!
        _ = try await core.syncCoordinator.trackEvent(
            name: "promo_seen",
            at: Date(),
            properties: [:]
        )
        let syncTask = Task {
            try await core.syncCoordinator.sync(open: true)
        }

        // Wait until Sync #2 (stateful reconciliation sync) is actively in flight and held!
        await secondSyncEntered.wait()
        let intermediate = await core.syncCoordinator.currentState()
        XCTAssertTrue(
            intermediate.hasPendingReconciledSync.value,
            "Intermediate snapshot must hold the counted-event reconciliation barrier while Sync #2 is in flight"
        )

        // Offer `promo_seen` to PrimerHost while Sync #2 is held — server-gated start MUST NOT launch
        // on the pre-reconciliation intermediate snapshot!
        await host.offer(PrimerEvent(name: "promo_seen", at: Date().addingTimeInterval(1), values: [:], person: 1))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(
            host.recordsStarted,
            0,
            "Server-gated start MUST remain blocked behind the counted-event reconciliation barrier until Sync #2 completes"
        )

        // Release Sync #2 -> reconciled live answer lands -> deferred server-gated start launches!
        await releaseSecondSync.open()
        let finalSnap = try await syncTask.value
        XCTAssertFalse(finalSnap.hasPendingReconciledSync.value)

        let deadline = Date().addingTimeInterval(3.0)
        while host.recordsStarted == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertEqual(host.recordsStarted, 1, "Deferred server-gated start must launch once counted-event reconciliation finishes")

        await core.shutdown()
    }

    // MARK: - 6b. Unacknowledged Prior Said::Start Blocks Live Answer Admission Until Retired

    func testUnacknowledgedPriorStartBlocksAskIfCurrentUntilRetired() throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "serverGatedCounted", from: root)
        let wireAnswers = try XCTUnwrap(root["wireAnswers"] as? [String: String])
        let liveAnswer = try Self.dataFromHex(try XCTUnwrap(wireAnswers["currentEmptyHeldHex"]))

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let session = try planHandle.openSession()
        _ = try session.online(true, now: 1_000)
        _ = try session.clear(true, now: 1_000)
        XCTAssertNotNil(try session.askIfCurrent(), "Fresh session without unsaid start must be eligible for askIfCurrent")

        // Start once without acknowledging the emitted Said::Start report.
        _ = try session.start(event: "promo_seen", now: 1_000)
        try session.say()
        let reportsBeforeSave = try session.reports()
        XCTAssertFalse(reportsBeforeSave.isEmpty, "Starting a cloud session must emit an unacknowledged Said::Start report")
        XCTAssertNil(
            try session.askIfCurrent(),
            "Session with an unacknowledged prior Said::Start must withhold askIfCurrent until server acknowledges"
        )

        // Persist and restore into a brand-new session (simulating relaunch before the report reached server).
        let saved = try session.disk()
        let restored = try planHandle.openSession()
        try restored.restore(saved)
        _ = try restored.online(true, now: 2_000)
        _ = try restored.clear(true, now: 2_000)
        let reportsAfterRestore = try restored.reports()
        XCTAssertFalse(reportsAfterRestore.isEmpty, "Restored session must retain unacknowledged Said::Start")
        XCTAssertNil(
            try restored.askIfCurrent(),
            "Restored session with unacknowledged prior Said::Start must still refuse askIfCurrent"
        )

        // Once the server acknowledges the unsaid report via `taken(through:)`, `askIfCurrent` reopens
        // and the session admits the live server answer cleanly.
        let lastNumber = try XCTUnwrap(reportsAfterRestore.last?.number)
        _ = try restored.taken(through: lastNumber)
        XCTAssertTrue(try restored.reports().isEmpty)
        XCTAssertNotNil(
            try restored.askIfCurrent(),
            "After retiring unacknowledged prior Said::Start, askIfCurrent must reopen"
        )
        _ = try restored.answer(liveAnswer)
    }

    // MARK: - 7. Per-Screen Asset Scoping, Global Ordinal Preservation & Tier-3 Prefetch

    func testPerScreenAssetScopingExcludesScreen2AssetsFromScreen1Tier0AndPreservesGlobalOrdinals() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, spec) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let routeOrdinals = try XCTUnwrap(spec["routeAssetOrdinals"] as? [String: [Int]])
        let expectedFirst = try XCTUnwrap(routeOrdinals["first"])
        let expectedSheet = try XCTUnwrap(routeOrdinals["sheet_3d"])
        let unknownRoute = try XCTUnwrap(spec["unknownRoute"] as? String)
        let excludedPaths = Set(try XCTUnwrap(spec["screen1ExcludedPaths"] as? [String]))

        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        // 1. Verify exact global asset ordinals and `nux_machine_scene_screen_assets` output.
        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let session = try planHandle.openSession()
        let allAssets = try session.sceneAssets()
        XCTAssertEqual(allAssets.count, 7)
        XCTAssertEqual(try session.sceneScreenAssets(for: "first"), expectedFirst)
        XCTAssertEqual(try session.sceneScreenAssets(for: "sheet_3d"), expectedSheet)
        XCTAssertThrowsError(try session.sceneScreenAssets(for: unknownRoute)) { error in
            XCTAssertEqual(error as? NuxMachineError, .outOfRange)
        }

        // Confirm off-screen assets strictly precede Screen-1 assets in global ordinal order.
        XCTAssertEqual(allAssets[1], .font(path: "assets/b_sheet_font.ttf"))
        XCTAssertEqual(allAssets[2], .font(path: "assets/f_screen1_font.ttf"))
        XCTAssertEqual(allAssets[3], .picture(path: "assets/c_sheet_photo.png"))
        XCTAssertEqual(allAssets[4], .picture(path: "assets/d_screen1_hero.png"))
        XCTAssertEqual(allAssets[5], .picture(path: "assets/e_custom_overlay.png"))
        XCTAssertEqual(allAssets[6], .model3d(path: "assets/a_sheet_model.glb"))

        // 2. Drive NuxMachineEdge with Tier-0 sync cache holding ONLY Screen-1's font,
        //    gating Screen-1's deferred images at P1 AND gating/failing ALL Screen-2 assets!
        let source = P34ScopedByteSource(
            syncCachedFiles: [
                "assets/f_screen1_font.ttf": screen1Font,
                // Even if Screen-2's .glb/.ttf/.png were on disk, Screen-1 MUST NOT sync-read them!
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
            ],
            asyncFiles: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
                "assets/d_screen1_hero.png": screen1Hero,
                "assets/e_custom_overlay.png": customOverlay,
                "assets/f_screen1_font.ttf": screen1Font,
            ]
        )

        let reportedAssets = P34LockedBox<[NuxMachineAssets]>([])
        let edge = NuxMachineEdge(
            session: session,
            store: P34NoopStore(),
            bytes: source,
            allowPlaceholderImages: true,
            onReport: { report in
                if case .delivered(_, let rows) = report {
                    for row in rows {
                        if case .assets(let state) = row {
                            reportedAssets.mutate { $0.append(state) }
                        }
                    }
                }
            }
        )

        // Start experience -> presents Screen 1 ("first").
        await edge.start(event: "opened", now: 1_000)
        let stack1 = await edge.stack
        XCTAssertEqual(stack1.map(\.route), ["first"])
        let screen1Shown = try XCTUnwrap(stack1.first?.shown)

        // Screen 1 MUST open IMMEDIATELY with zero blocking on Screen-2 assets!
        let screen1Drawing = await edge.drawing(for: screen1Shown)
        XCTAssertNotNil(screen1Drawing, "Screen 1 must open immediately without waiting on Screen-2 .glb/font/photo")
        XCTAssertTrue(
            reportedAssets.get().isEmpty,
            "Screen 1 must open immediately with zero .waiting/.failed asset transitions (zero shimmer); got \(reportedAssets.get())"
        )

        // Verify Tier-0 `cachedBytesSyncWithCost` NEVER touched ANY Screen-2 asset!
        let syncLookups = source.syncLookupPaths()
        for excluded in excludedPaths {
            XCTAssertFalse(
                syncLookups.contains(excluded),
                "Tier-0 cachedBytesSync MUST NOT read off-screen Screen-2 asset \(excluded); lookups=\(syncLookups)"
            )
        }
        XCTAssertTrue(
            syncLookups.contains("assets/f_screen1_font.ttf"),
            "Tier-0 cachedBytesSync must read Screen-1 blocking font"
        )

        // Verify original global asset ordinal preservation on Screen 1's mounted player:
        // `assets/f_screen1_font.ttf` is global ordinal 2 (after off-screen `b_sheet_font.ttf` at ordinal 1!).
        // Its face entry MUST stay at key 2 (not shifted to 1)!
        if let drawing = screen1Drawing {
            XCTAssertNotNil(
                drawing.faces[2],
                "Screen-1 font face must retain original global ordinal 2 even when off-screen ordinal 1 is skipped"
            )
            XCTAssertNil(
                drawing.faces[1],
                "Skipped off-screen font at global ordinal 1 must not be decoded into Screen-1 faces"
            )
        }

        // Verify Screen-1 deferred images (including in-scene custom overlay!) were requested at `.visible` (P1)
        // while Screen-2 `.glb`/font/photo were requested ONLY at `.prefetch` (P2) — never `.critical` (P0)!
        await source.waitUntilRequested("assets/d_screen1_hero.png")
        await source.waitUntilRequested("assets/e_custom_overlay.png")
        await source.waitUntilRequested("assets/a_sheet_model.glb")
        await source.waitUntilRequested("assets/b_sheet_font.ttf")
        await source.waitUntilRequested("assets/c_sheet_photo.png")
        XCTAssertEqual(source.lastRequestedPriority(for: "assets/d_screen1_hero.png"), .visible)
        XCTAssertEqual(source.lastRequestedPriority(for: "assets/e_custom_overlay.png"), .visible)
        XCTAssertEqual(source.lastRequestedPriority(for: "assets/a_sheet_model.glb"), .prefetch)
        XCTAssertEqual(source.lastRequestedPriority(for: "assets/b_sheet_font.ttf"), .prefetch)
        XCTAssertEqual(source.lastRequestedPriority(for: "assets/c_sheet_photo.png"), .prefetch)

        // Failing Screen-2 `.glb` during background P2 prefetch MUST NOT poison Screen 1 into `.failed`!
        await source.failNext("assets/a_sheet_model.glb")
        await source.release("assets/a_sheet_model.glb")
        await source.release("assets/d_screen1_hero.png")
        await source.release("assets/e_custom_overlay.png")
        await edge.assetsAnswered()
        await edge.assetAnswered(path: "assets/a_sheet_model.glb")
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)
        XCTAssertTrue(
            reportedAssets.get().isEmpty,
            "Background P2 failure of Screen-2 .glb must not emit .failed or .waiting on Screen 1; got \(reportedAssets.get())"
        )

        // Now navigate to Screen 2 (`sheet_3d`) via semantic tap on `"Open 3D Sheet"`!
        // Clear sync cache for Screen-2 assets so we prove Screen-2 promotes in-flight P2 prefetch
        // (`b_sheet_font.ttf`, `c_sheet_photo.png`) AND retries failed P2 prefetch (`a_sheet_model.glb`) at P0!
        source.removeFromSyncCache("assets/a_sheet_model.glb")
        source.removeFromSyncCache("assets/b_sheet_font.ttf")
        source.removeFromSyncCache("assets/c_sheet_photo.png")
        await source.resetGate("assets/a_sheet_model.glb")

        let maybeScreen1Player = await edge.screen(for: screen1Shown)
        let screen1Player = try XCTUnwrap(maybeScreen1Player)
        try await screen1Player.setLayoutSize(width: 390, height: 844)
        _ = try await screen1Player.resize(pixelWidth: 390, pixelHeight: 844)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_032)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "Expected Metal device for semantic frame capture")
        let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.drawableSize = CGSize(width: 390, height: 844)
            layer.maximumDrawableCount = 2
            layer.allowsNextDrawableTimeout = true
            return layer.nextDrawable().map(NuxieNativeDrawable.init)
        }
        let nativeDrawable = try XCTUnwrap(drawableOpt, "Expected Metal drawable for semantic frame capture")
        let renderedGate = P34Gate()
        let rendered = try await screen1Player.renderFrame(
            layoutScaleFactor: 1.0,
            drawable: .available(nativeDrawable),
            clearColor: 0x00000000,
            capturesSemantics: true,
            completion: { Task { await renderedGate.open() } }
        )
        await renderedGate.wait()
        let snapshot = try XCTUnwrap(rendered.semantics, "Rendered Screen-1 frame must produce semantic capture")
        let openSheetNode = try XCTUnwrap(
            snapshot.tree.nodes.first(where: { $0.label == "Open 3D Sheet" }),
            "Expected 'Open 3D Sheet' button in Screen-1 semantic snapshot: \(snapshot.tree.nodes.map(\.label))"
        )
        _ = await edge.frame(
            semanticTaps: [NuxMachineSemanticTap(captureID: snapshot.id, nodeID: openSheetNode.id)],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_048
        )

        let stack2 = await edge.stack
        XCTAssertEqual(stack2.map(\.route), ["first", "sheet_3d"])
        let screen2Shown = try XCTUnwrap(stack2.last?.shown)

        // Screen 2 MUST be held waiting for its own blocking `.glb` and font promoted to `.critical` (P0)!
        await source.waitUntilRequested("assets/a_sheet_model.glb", priority: .critical)
        await source.waitUntilRequested("assets/b_sheet_font.ttf", priority: .critical)
        let screen2BeforeArrival = await edge.screen(for: screen2Shown)
        XCTAssertNil(screen2BeforeArrival, "Screen 2 must hold until its blocking .glb and font arrive at P0")
        if case .waiting(let pendingPaths)? = reportedAssets.get().last {
            XCTAssertTrue(
                Set(pendingPaths).isSuperset(of: ["assets/a_sheet_model.glb", "assets/b_sheet_font.ttf"]),
                "Screen 2 .waiting paths should include its blocking .glb and font; got \(pendingPaths)"
            )
        } else {
            XCTFail("Screen 2 must transition asset state to .waiting while blocked on its own .glb/font; got \(reportedAssets.get())")
        }

        // Release Screen-2 blocking assets -> Screen 2 opens cleanly with baked `.glb` and ordinal-1 font face!
        await source.release("assets/a_sheet_model.glb")
        await source.release("assets/b_sheet_font.ttf")
        await source.release("assets/c_sheet_photo.png")
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_064)

        let screen2Drawing = await edge.drawing(for: screen2Shown)
        XCTAssertNotNil(screen2Drawing, "Screen 2 must open once its P0 .glb and font arrive")
        XCTAssertEqual(reportedAssets.get().last, .ready, "Screen 2 must return asset state to .ready once its blocking assets arrive")
        if let drawing2 = screen2Drawing {
            XCTAssertNotNil(drawing2.faces[1], "Screen-2 font face must retain original global ordinal 1")
            XCTAssertNil(drawing2.faces[2], "Off-screen Screen-1 font at global ordinal 2 must not be loaded into Screen-2")
        }

        try await edge.close()
    }

    func testPoppingFailedScreen2RecoversScreen1AndAllowsCleanRevisit() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let session = try planHandle.openSession()

        let source = P34ScopedByteSource(
            syncCachedFiles: [
                "assets/f_screen1_font.ttf": screen1Font,
                "assets/d_screen1_hero.png": screen1Hero,
                "assets/e_custom_overlay.png": customOverlay,
            ],
            asyncFiles: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
                "assets/d_screen1_hero.png": screen1Hero,
                "assets/e_custom_overlay.png": customOverlay,
                "assets/f_screen1_font.ttf": screen1Font,
            ]
        )

        let reportedAssets = P34LockedBox<[NuxMachineAssets]>([])
        let edge = NuxMachineEdge(
            session: session,
            store: P34NoopStore(),
            bytes: source,
            allowPlaceholderImages: true,
            onReport: { report in
                if case .delivered(_, let rows) = report {
                    for row in rows {
                        if case .assets(let state) = row {
                            reportedAssets.mutate { $0.append(state) }
                        }
                    }
                }
            }
        )

        await edge.start(event: "opened", now: 1_000)
        let stackInitial = await edge.stack
        let screen1Shown = try XCTUnwrap(stackInitial.first?.shown)
        let maybeScreen1Player = await edge.screen(for: screen1Shown)
        let screen1Player = try XCTUnwrap(maybeScreen1Player)
        try await screen1Player.setLayoutSize(width: 390, height: 844)
        _ = try await screen1Player.resize(pixelWidth: 390, pixelHeight: 844)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_016)

        // Render Screen 1 to capture semantic tap target for opening Screen 2 (`sheet_3d`).
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let captureOpenSheetTap: () async throws -> NuxMachineSemanticTap = {
            let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
                let layer = CAMetalLayer()
                layer.device = device
                layer.pixelFormat = .bgra8Unorm
                layer.framebufferOnly = false
                layer.drawableSize = CGSize(width: 390, height: 844)
                layer.maximumDrawableCount = 2
                layer.allowsNextDrawableTimeout = true
                return layer.nextDrawable().map(NuxieNativeDrawable.init)
            }
            let drawable = try XCTUnwrap(drawableOpt)
            let gate = P34Gate()
            let rendered = try await screen1Player.renderFrame(
                layoutScaleFactor: 1.0,
                drawable: .available(drawable),
                clearColor: 0x00000000,
                capturesSemantics: true,
                completion: { Task { await gate.open() } }
            )
            await gate.wait()
            let semantics = try XCTUnwrap(rendered.semantics)
            let node = try XCTUnwrap(semantics.tree.nodes.first(where: { $0.label == "Open 3D Sheet" }))
            return NuxMachineSemanticTap(captureID: semantics.id, nodeID: node.id)
        }

        // Navigate to Screen 2 and fail its required `.glb` at P0 -> `.failed` reported.
        let tap1 = try await captureOpenSheetTap()
        _ = await edge.frame(
            semanticTaps: [tap1],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_032
        )
        let stackAfterPush1 = await edge.stack
        XCTAssertEqual(stackAfterPush1.map(\.route), ["first", "sheet_3d"])
        let screen2FirstShown = try XCTUnwrap(stackAfterPush1.last?.shown)

        await source.waitUntilRequested("assets/a_sheet_model.glb", priority: .critical)
        await source.failNext("assets/a_sheet_model.glb")
        await source.release("assets/a_sheet_model.glb")
        await source.release("assets/b_sheet_font.ttf")
        await source.release("assets/c_sheet_photo.png")
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_048)

        if case .failed(let failures)? = reportedAssets.get().last {
            XCTAssertTrue(failures.contains(where: { $0.path == "assets/a_sheet_model.glb" }))
        } else {
            XCTFail("Expected .failed for Screen 2 .glb; got \(reportedAssets.get())")
        }

        // Close/pop Screen 2 -> Screen 1 must return to `.ready` AND schedule a fresh draw
        // (`waitingForFrame() == true`) so recovery-shell dismissal never stalls behind shimmer!
        await edge.closed(screen2FirstShown, now: 1_064)
        let stackAfterPop = await edge.stack
        XCTAssertEqual(stackAfterPop.map(\.route), ["first"])
        XCTAssertEqual(reportedAssets.get().last, .ready, "Popping failed Screen 2 must restore asset state to .ready")
        let needsDraw = await edge.waitingForFrame()
        XCTAssertTrue(needsDraw, "Transitioning from .failed to .ready after popping Screen 2 must mark Screen 1 undrawn")
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_080)

        // Re-navigate to Screen 2 with `.glb` now succeeding -> stale failure from the popped
        // page must NOT poison Screen 2; it must retry cleanly and mount!
        await source.resetGate("assets/a_sheet_model.glb")
        let tap2 = try await captureOpenSheetTap()
        _ = await edge.frame(
            semanticTaps: [tap2],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_096
        )
        let stackAfterPush2 = await edge.stack
        XCTAssertEqual(stackAfterPush2.map(\.route), ["first", "sheet_3d"])
        let screen2SecondShown = try XCTUnwrap(stackAfterPush2.last?.shown)
        await source.release("assets/a_sheet_model.glb")
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_112)

        let screen2Drawing = await edge.drawing(for: screen2SecondShown)
        XCTAssertNotNil(screen2Drawing, "Revisited Screen 2 must retry cleanly and open after earlier failure was popped")
        XCTAssertEqual(reportedAssets.get().last, .ready)

        try await edge.close()
    }

    // MARK: - 8. UNIV-8814: Cooperative In-Place P2 -> P0/P1 Promotion Without Cancelling Active PrimerFiles Downloads

    func testPromotedScreen2PrefetchJoinsActivePrimerFilesTransferWithSingleHTTPRequestAndBoostsPriority() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        let screen2Paths: Set<String> = [
            "assets/a_sheet_model.glb",
            "assets/b_sheet_font.ttf",
            "assets/c_sheet_photo.png",
        ]
        let allAssets: [(path: String, kind: String, key: String, contentType: String, bytes: Data)] = [
            ("assets/a_sheet_model.glb", "model3d", "assets/a_sheet_model.glb", "model/gltf-binary", sheetGlb),
            ("assets/b_sheet_font.ttf", "font", "assets/b_sheet_font.ttf", "font/ttf", sheetFont),
            ("assets/c_sheet_photo.png", "image", "assets/c_sheet_photo.png", "image/png", sheetPhoto),
            ("assets/d_screen1_hero.png", "image", "assets/d_screen1_hero.png", "image/png", screen1Hero),
            ("assets/e_custom_overlay.png", "image", "assets/e_custom_overlay.png", "image/png", customOverlay),
            ("assets/f_screen1_font.ttf", "font", "assets/f_screen1_font.ttf", "font/ttf", screen1Font),
        ]

        let entry = try Self.signedExperience(
            experienceId: "exp_univ_8814_promote",
            planBytes: planBytes,
            assets: allAssets
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        let hostName = "univ8814-promote-\(UUID().uuidString.lowercased()).test"
        let controller = P34ChunkedAssetController(
            payloads: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
            ],
            pausedPaths: screen2Paths
        )
        P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
        defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }

        let filesDir = tempDir.appendingPathComponent("univ8814-promote-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: urlSession)
        // Pre-seed Screen 1 assets on disk so Screen 1 opens immediately on Tier-0
        // and schedules Screen 2's 3 uncached assets at P2 (2 active, 1 queued).
        for screen1Bytes in [screen1Font, screen1Hero, customOverlay] {
            _ = try await files.ingestVerifiedBlob(
                sha256: Self.sha256Hex(screen1Bytes),
                bytes: screen1Bytes,
                expectedSize: screen1Bytes.count
            )
        }

        let scheduler = PrimerMediaScheduler(maxCritical: 4, maxVisible: 4, maxPrefetch: 2)
        let activeAskDelta = P34LockedBox<Int>(0)
        let totalAskStarts = P34LockedBox<Int>(0)
        let byteSource = PrimerByteSource(
            publication: publication,
            base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
            files: files,
            scheduler: scheduler
        ) { asking in
            if asking {
                totalAskStarts.mutate { $0 += 1 }
                activeAskDelta.mutate { $0 += 1 }
            } else {
                activeAskDelta.mutate { $0 -= 1 }
            }
        }

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let machineSession = try planHandle.openSession()
        let reportedAssets = P34LockedBox<[NuxMachineAssets]>([])
        let edge = NuxMachineEdge(
            session: machineSession,
            store: P34NoopStore(),
            bytes: byteSource,
            allowPlaceholderImages: true,
            onReport: { report in
                if case .delivered(_, let rows) = report {
                    for row in rows {
                        if case .assets(let state) = row {
                            reportedAssets.mutate { $0.append(state) }
                        }
                    }
                }
            }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack1 = await edge.stack
        XCTAssertEqual(stack1.map(\.route), ["first"])
        let screen1Shown = try XCTUnwrap(stack1.first?.shown)

        // Wait until 2 of Screen 2's P2 prefetches are actively mid-transfer in PrimerFiles
        // (first HTTP chunk already received and paused) and the 3rd is queued in pendingPrefetch.
        await controller.waitForFirstChunkCount(2)
        let statsDeadline = Date().addingTimeInterval(3.0)
        while Date() < statsDeadline {
            let s = await scheduler.stats()
            if s.activeP2 == 2 && s.pendingP2 == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let beforeStats = await scheduler.stats()
        XCTAssertEqual(beforeStats.activeP2, 2, "Expected 2 active P2 transfers before navigation")
        XCTAssertEqual(beforeStats.pendingP2, 1, "Expected 1 queued P2 transfer before navigation")
        let activeBeforePromotion = controller.pathsWithFirstChunk()
        XCTAssertEqual(activeBeforePromotion.count, 2)
        for path in activeBeforePromotion {
            XCTAssertEqual(controller.requestCount(for: path), 1, "\(path) should have 1 HTTP request before promotion")
            XCTAssertEqual(controller.cancelCount(for: path), 0, "\(path) must not have been cancelled before promotion")
            XCTAssertEqual(
                controller.initialPriority(for: path),
                URLSessionTask.lowPriority,
                "\(path) should start at URLSessionTask.lowPriority while at P2"
            )
        }

        // Navigate to Screen 2 (`sheet_3d`) via semantic tap on `"Open 3D Sheet"`.
        let tap = try await captureSemanticTap(
            edge: edge,
            shown: screen1Shown,
            label: "Open 3D Sheet",
            now: 1_016
        )
        _ = await edge.frame(
            semanticTaps: [tap],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_032
        )

        let stack2 = await edge.stack
        XCTAssertEqual(stack2.map(\.route), ["first", "sheet_3d"])
        let screen2Shown = try XCTUnwrap(stack2.last?.shown)

        // All 3 Screen-2 assets must now be actively mid-transfer (the 2 previously active P2
        // transfers promoted in place without cancellation + the 3rd queued asset promoted into P0/P1!).
        await controller.waitForFirstChunkCount(3)
        let promoStatsDeadline = Date().addingTimeInterval(3.0)
        while Date() < promoStatsDeadline {
            let s = await scheduler.stats()
            if s.activeP0 == 2 && s.activeP1 == 1 && s.activeP2 == 0 && s.pendingP2 == 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let promotedStats = await scheduler.stats()
        XCTAssertEqual(promotedStats.activeP0, 2, "Screen 2 .glb and .ttf must both occupy activeP0")
        XCTAssertEqual(promotedStats.activeP1, 1, "Screen 2 deferred .png must occupy activeP1")
        XCTAssertEqual(promotedStats.activeP2, 0, "No Screen 2 asset should remain in activeP2 after promotion")
        XCTAssertEqual(promotedStats.pendingP2, 0, "Queued Screen 2 asset must be promoted out of pendingP2")

        // Verify live URLSessionTask.priority was boosted in place and ZERO HTTP requests were cancelled or restarted!
        let glbPriorityBoosted = await controller.waitForPriority(
            "assets/a_sheet_model.glb",
            atLeast: URLSessionTask.highPriority
        )
        let fontPriorityBoosted = await controller.waitForPriority(
            "assets/b_sheet_font.ttf",
            atLeast: URLSessionTask.highPriority
        )
        let photoPriorityBoosted = await controller.waitForPriority(
            "assets/c_sheet_photo.png",
            atLeast: URLSessionTask.defaultPriority
        )
        XCTAssertTrue(glbPriorityBoosted, "Promoted .glb URLSessionTask priority must boost to highPriority")
        XCTAssertTrue(fontPriorityBoosted, "Promoted .ttf URLSessionTask priority must boost to highPriority")
        XCTAssertTrue(photoPriorityBoosted, "Promoted .png URLSessionTask priority must boost to at least defaultPriority")

        for path in screen2Paths {
            XCTAssertEqual(controller.requestCount(for: path), 1, "\(path) must have exact HTTP request count == 1 after promotion")
            XCTAssertEqual(controller.cancelCount(for: path), 0, "\(path) must NEVER be cancelled/restarted from byte 0 on promotion")
        }
        XCTAssertEqual(totalAskStarts.get(), 3, "In-place promotion must reuse the 3 existing asks without spawning duplicates")

        // Release the second half of every paused HTTP stream -> Screen 2 completes seamlessly!
        for path in screen2Paths {
            controller.release(path)
        }
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_048)

        let screen2Drawing = await edge.drawing(for: screen2Shown)
        XCTAssertNotNil(screen2Drawing, "Screen 2 must mount cleanly once promoted single-flight transfers complete")
        XCTAssertEqual(reportedAssets.get().last, .ready)
        if let drawing2 = screen2Drawing {
            XCTAssertNotNil(drawing2.faces[1], "Screen 2 font face at global ordinal 1 must be decoded from promoted transfer")
        }
        for path in screen2Paths {
            XCTAssertEqual(controller.requestCount(for: path), 1, "Final HTTP request count for \(path) must stay == 1")
            XCTAssertEqual(controller.cancelCount(for: path), 0, "Final HTTP cancel count for \(path) must stay == 0")
        }

        let afterStats = await scheduler.stats()
        XCTAssertEqual(afterStats.activeP0, 0)
        XCTAssertEqual(afterStats.activeP1, 0)
        XCTAssertEqual(afterStats.activeP2, 0)
        XCTAssertEqual(activeAskDelta.get(), 0, "PrimerByteSource asking(true/false) must stay strictly balanced")

        try await edge.close()
        await files.close()
    }

    func testClosingEdgeAfterPromotionCancelsUnderlyingPrimerFilesTransferCleanly() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        let screen2Paths: Set<String> = [
            "assets/a_sheet_model.glb",
            "assets/b_sheet_font.ttf",
            "assets/c_sheet_photo.png",
        ]
        let entry = try Self.signedExperience(
            experienceId: "exp_univ_8814_close",
            planBytes: planBytes,
            assets: [
                ("assets/a_sheet_model.glb", "model3d", "assets/a_sheet_model.glb", "model/gltf-binary", sheetGlb),
                ("assets/b_sheet_font.ttf", "font", "assets/b_sheet_font.ttf", "font/ttf", sheetFont),
                ("assets/c_sheet_photo.png", "image", "assets/c_sheet_photo.png", "image/png", sheetPhoto),
                ("assets/d_screen1_hero.png", "image", "assets/d_screen1_hero.png", "image/png", screen1Hero),
                ("assets/e_custom_overlay.png", "image", "assets/e_custom_overlay.png", "image/png", customOverlay),
                ("assets/f_screen1_font.ttf", "font", "assets/f_screen1_font.ttf", "font/ttf", screen1Font),
            ]
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        let hostName = "univ8814-close-\(UUID().uuidString.lowercased()).test"
        let controller = P34ChunkedAssetController(
            payloads: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
            ],
            pausedPaths: screen2Paths
        )
        P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
        defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }

        let filesDir = tempDir.appendingPathComponent("univ8814-close-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: urlSession)
        for screen1Bytes in [screen1Font, screen1Hero, customOverlay] {
            _ = try await files.ingestVerifiedBlob(
                sha256: Self.sha256Hex(screen1Bytes),
                bytes: screen1Bytes,
                expectedSize: screen1Bytes.count
            )
        }

        let scheduler = PrimerMediaScheduler(maxCritical: 4, maxVisible: 4, maxPrefetch: 3)
        let activeAskDelta = P34LockedBox<Int>(0)
        let byteSource = PrimerByteSource(
            publication: publication,
            base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
            files: files,
            scheduler: scheduler
        ) { asking in
            activeAskDelta.mutate { $0 += asking ? 1 : -1 }
        }

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let machineSession = try planHandle.openSession()
        let edge = NuxMachineEdge(
            session: machineSession,
            store: P34NoopStore(),
            bytes: byteSource,
            allowPlaceholderImages: true,
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack1 = await edge.stack
        let screen1Shown = try XCTUnwrap(stack1.first?.shown)

        // Wait until all 3 Screen-2 P2 prefetches are paused mid-transfer inside PrimerFiles.
        await controller.waitForFirstChunkCount(3)

        // Navigate to Screen 2 so all 3 promote in place to P0/P1 without restarting.
        let tap = try await captureSemanticTap(
            edge: edge,
            shown: screen1Shown,
            label: "Open 3D Sheet",
            now: 1_016
        )
        _ = await edge.frame(
            semanticTaps: [tap],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_032
        )
        let glbBoosted = await controller.waitForPriority(
            "assets/a_sheet_model.glb",
            atLeast: URLSessionTask.highPriority
        )
        XCTAssertTrue(glbBoosted)
        for path in screen2Paths {
            XCTAssertEqual(controller.requestCount(for: path), 1)
            XCTAssertEqual(controller.cancelCount(for: path), 0)
        }

        // Now close the edge while all 3 promoted downloads are still mid-transfer ->
        // every underlying PrimerFiles HTTP transfer must cancel cleanly!
        try await edge.close()
        for path in screen2Paths {
            await controller.waitForCancellation(path)
            XCTAssertEqual(controller.requestCount(for: path), 1, "\(path) must not restart on close")
            XCTAssertEqual(controller.cancelCount(for: path), 1, "\(path) HTTP transfer must cancel when edge closes")
        }

        let drainDeadline = Date().addingTimeInterval(3.0)
        while Date() < drainDeadline {
            let s = await scheduler.stats()
            if s.activeP0 == 0 && s.activeP1 == 0 && s.activeP2 == 0 && activeAskDelta.get() == 0 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let finalStats = await scheduler.stats()
        XCTAssertEqual(finalStats.activeP0, 0)
        XCTAssertEqual(finalStats.activeP1, 0)
        XCTAssertEqual(finalStats.activeP2, 0)
        XCTAssertEqual(activeAskDelta.get(), 0, "asking(true/false) must return to 0 after edge.close()")

        // No partial/corrupt files may exist in PrimerFiles canonical sha256 storage.
        let glbPlace = await files.place(Self.sha256Hex(sheetGlb))
        XCTAssertFalse(FileManager.default.fileExists(atPath: glbPlace.path))

        await files.close()
    }

    func testFailingPromotedPrimerFilesTransferSurfacesRecoveryOnScreen2() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        let entry = try Self.signedExperience(
            experienceId: "exp_univ_8814_fail_after_promo",
            planBytes: planBytes,
            assets: [
                ("assets/a_sheet_model.glb", "model3d", "assets/a_sheet_model.glb", "model/gltf-binary", sheetGlb),
                ("assets/b_sheet_font.ttf", "font", "assets/b_sheet_font.ttf", "font/ttf", sheetFont),
                ("assets/c_sheet_photo.png", "image", "assets/c_sheet_photo.png", "image/png", sheetPhoto),
                ("assets/d_screen1_hero.png", "image", "assets/d_screen1_hero.png", "image/png", screen1Hero),
                ("assets/e_custom_overlay.png", "image", "assets/e_custom_overlay.png", "image/png", customOverlay),
                ("assets/f_screen1_font.ttf", "font", "assets/f_screen1_font.ttf", "font/ttf", screen1Font),
            ]
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        let hostName = "univ8814-fail-\(UUID().uuidString.lowercased()).test"
        let controller = P34ChunkedAssetController(
            payloads: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
            ],
            pausedPaths: ["assets/a_sheet_model.glb"]
        )
        P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
        defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }

        let filesDir = tempDir.appendingPathComponent("univ8814-fail-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: urlSession)
        for screen1Bytes in [screen1Font, screen1Hero, customOverlay] {
            _ = try await files.ingestVerifiedBlob(
                sha256: Self.sha256Hex(screen1Bytes),
                bytes: screen1Bytes,
                expectedSize: screen1Bytes.count
            )
        }

        let scheduler = PrimerMediaScheduler(maxCritical: 4, maxVisible: 4, maxPrefetch: 3)
        let activeAskDelta = P34LockedBox<Int>(0)
        let byteSource = PrimerByteSource(
            publication: publication,
            base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
            files: files,
            scheduler: scheduler
        ) { asking in
            activeAskDelta.mutate { $0 += asking ? 1 : -1 }
        }

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let machineSession = try planHandle.openSession()
        let reportedAssets = P34LockedBox<[NuxMachineAssets]>([])
        let edge = NuxMachineEdge(
            session: machineSession,
            store: P34NoopStore(),
            bytes: byteSource,
            allowPlaceholderImages: true,
            onReport: { report in
                if case .delivered(_, let rows) = report {
                    for row in rows {
                        if case .assets(let state) = row {
                            reportedAssets.mutate { $0.append(state) }
                        }
                    }
                }
            }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack1 = await edge.stack
        let screen1Shown = try XCTUnwrap(stack1.first?.shown)

        // Wait for .glb to pause mid-transfer at P2 while Screen 1 remains healthy.
        await controller.waitForFirstChunk("assets/a_sheet_model.glb")
        XCTAssertTrue(reportedAssets.get().isEmpty)

        // Navigate to Screen 2 -> promotes .glb in place to P0.
        let tap = try await captureSemanticTap(
            edge: edge,
            shown: screen1Shown,
            label: "Open 3D Sheet",
            now: 1_016
        )
        _ = await edge.frame(
            semanticTaps: [tap],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_032
        )
        let glbBoosted = await controller.waitForPriority(
            "assets/a_sheet_model.glb",
            atLeast: URLSessionTask.highPriority
        )
        XCTAssertTrue(glbBoosted)

        // Now fail the promoted in-flight HTTP transfer -> Screen 2 must report `.failed(.offline)`.
        controller.fail("assets/a_sheet_model.glb", error: URLError(.notConnectedToInternet))
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_048)

        XCTAssertEqual(controller.requestCount(for: "assets/a_sheet_model.glb"), 1)
        XCTAssertEqual(controller.cancelCount(for: "assets/a_sheet_model.glb"), 0)
        if case .failed(let failures)? = reportedAssets.get().last {
            XCTAssertEqual(failures.map(\.path), ["assets/a_sheet_model.glb"])
            XCTAssertEqual(failures.first?.reason, .offline)
        } else {
            XCTFail("Failing a promoted P2->P0 transfer must surface .failed recovery on Screen 2; got \(reportedAssets.get())")
        }
        let askDrainDeadline = Date().addingTimeInterval(3.0)
        while activeAskDelta.get() != 0, Date() < askDrainDeadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(activeAskDelta.get(), 0)

        try await edge.close()
        await files.close()
    }

    func testSimultaneousPromotedP2AndSiblingNewP0ProtectsPromotedAssetWhilePreemptingUnrelatedP2() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "perScreenAssets", from: root)
        let assetsBase = Self.fixturesRoot().appendingPathComponent("sdk/fast-launch/per-screen-assets")
        let sheetGlb = try Data(contentsOf: assetsBase.appendingPathComponent("assets/a_sheet_model.glb"))
        let sheetFont = try Data(contentsOf: assetsBase.appendingPathComponent("assets/b_sheet_font.ttf"))
        let sheetPhoto = try Data(contentsOf: assetsBase.appendingPathComponent("assets/c_sheet_photo.png"))
        let screen1Hero = try Data(contentsOf: assetsBase.appendingPathComponent("assets/d_screen1_hero.png"))
        let customOverlay = try Data(contentsOf: assetsBase.appendingPathComponent("assets/e_custom_overlay.png"))
        let screen1Font = try Data(contentsOf: assetsBase.appendingPathComponent("assets/f_screen1_font.ttf"))

        let entry = try Self.signedExperience(
            experienceId: "exp_univ_8814_sibling_preempt",
            planBytes: planBytes,
            assets: [
                ("assets/a_sheet_model.glb", "model3d", "assets/a_sheet_model.glb", "model/gltf-binary", sheetGlb),
                ("assets/b_sheet_font.ttf", "font", "assets/b_sheet_font.ttf", "font/ttf", sheetFont),
                ("assets/c_sheet_photo.png", "image", "assets/c_sheet_photo.png", "image/png", sheetPhoto),
                ("assets/d_screen1_hero.png", "image", "assets/d_screen1_hero.png", "image/png", screen1Hero),
                ("assets/e_custom_overlay.png", "image", "assets/e_custom_overlay.png", "image/png", customOverlay),
                ("assets/f_screen1_font.ttf", "font", "assets/f_screen1_font.ttf", "font/ttf", screen1Font),
            ]
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        let hostName = "univ8814-sibling-\(UUID().uuidString.lowercased()).test"
        let controller = P34ChunkedAssetController(
            payloads: [
                "assets/a_sheet_model.glb": sheetGlb,
                "assets/b_sheet_font.ttf": sheetFont,
                "assets/c_sheet_photo.png": sheetPhoto,
            ],
            pausedPaths: ["assets/a_sheet_model.glb", "assets/b_sheet_font.ttf"]
        )
        P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
        defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }

        let filesDir = tempDir.appendingPathComponent("univ8814-sibling-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: urlSession)
        for screen1Bytes in [screen1Font, screen1Hero, customOverlay] {
            _ = try await files.ingestVerifiedBlob(
                sha256: Self.sha256Hex(screen1Bytes),
                bytes: screen1Bytes,
                expectedSize: screen1Bytes.count
            )
        }

        let scheduler = PrimerMediaScheduler(maxCritical: 4, maxVisible: 4, maxPrefetch: 4)
        let unrelatedStarted = P34Gate()
        let unrelatedPreempted = P34LockedBox<Bool>(false)
        let unrelatedP2Task = Task {
            try await scheduler.run(key: "unrelated_bg_sha", priority: .prefetch) {
                await unrelatedStarted.open()
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch is CancellationError {
                    unrelatedPreempted.set(true)
                    throw CancellationError()
                }
                return "unrelated_done"
            }
        }
        await unrelatedStarted.wait()

        let byteSource = PrimerByteSource(
            publication: publication,
            base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
            files: files,
            scheduler: scheduler,
            asking: { _ in }
        )

        let planHandle = try NuxMachinePlanHandle(plan: planBytes)
        let machineSession = try planHandle.openSession()
        let edge = NuxMachineEdge(
            session: machineSession,
            store: P34NoopStore(),
            bytes: byteSource,
            allowPlaceholderImages: true,
            onReport: { _ in }
        )

        await edge.start(event: "opened", now: 1_000)
        let stack1 = await edge.stack
        let screen1Shown = try XCTUnwrap(stack1.first?.shown)

        // Wait until both `.glb` and `.ttf` are mid-transfer at P2, then fail `.glb`
        // while at P2 (so on Screen 2 arrival, `.glb` starts a brand-new P0 task in the
        // SAME `sync()` that promotes in-flight `.ttf` from P2 -> P0!).
        await controller.waitForFirstChunk("assets/a_sheet_model.glb")
        await controller.waitForFirstChunk("assets/b_sheet_font.ttf")
        controller.fail("assets/a_sheet_model.glb", error: URLError(.notConnectedToInternet))
        await edge.assetAnswered(path: "assets/a_sheet_model.glb")

        // Navigate to Screen 2: `.ttf` promotes P2 -> P0 while sibling `.glb` starts a new P0.
        let tap = try await captureSemanticTap(
            edge: edge,
            shown: screen1Shown,
            label: "Open 3D Sheet",
            now: 1_016
        )
        _ = await edge.frame(
            semanticTaps: [tap],
            on: screen1Shown,
            elapsedSeconds: 1.0 / 60.0,
            now: 1_032
        )

        // Unrelated P2 must be preempted immediately, while promoted `.ttf` MUST stay alive
        // with requestCount == 1 and cancelCount == 0 despite sibling `.glb` starting at P0!
        let preemptDeadline = Date().addingTimeInterval(3.0)
        while !unrelatedPreempted.get(), Date() < preemptDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(unrelatedPreempted.get(), "Unrelated active P2 transfer must be preempted when Screen 2 promotes")
        let fontBoosted = await controller.waitForPriority(
            "assets/b_sheet_font.ttf",
            atLeast: URLSessionTask.highPriority
        )
        XCTAssertTrue(fontBoosted, "Promoted .ttf must boost to highPriority")
        XCTAssertEqual(controller.requestCount(for: "assets/b_sheet_font.ttf"), 1, "Sibling new P0 must not preempt promoted .ttf")
        XCTAssertEqual(controller.cancelCount(for: "assets/b_sheet_font.ttf"), 0, "Promoted .ttf must never be cancelled")

        // Wait for the retried P0 `.glb` to deliver its first chunk, then release both!
        let glbRetryDeadline = Date().addingTimeInterval(3.0)
        while controller.firstChunkCount(for: "assets/a_sheet_model.glb") < 2, Date() < glbRetryDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(controller.requestCount(for: "assets/a_sheet_model.glb"), 2)
        controller.release("assets/a_sheet_model.glb")
        controller.release("assets/b_sheet_font.ttf")
        await edge.assetsAnswered()
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_048)

        let stack2 = await edge.stack
        let screen2Shown = try XCTUnwrap(stack2.last?.shown)
        let screen2Drawing = await edge.drawing(for: screen2Shown)
        XCTAssertNotNil(screen2Drawing, "Screen 2 must mount cleanly after sibling P0 + promoted P2 complete")
        XCTAssertEqual(controller.requestCount(for: "assets/b_sheet_font.ttf"), 1)
        XCTAssertEqual(controller.cancelCount(for: "assets/b_sheet_font.ttf"), 0)

        await scheduler.cancelAll()
        _ = try? await unrelatedP2Task.value
        try await edge.close()
        await files.close()
    }

    func testPromotedQueuedP2AssetJumpsAheadOfRemainingP2ItemsInPrimerMediaScheduler() async throws {
        let blockerBytes = Data("blocker-p0-asset-bytes".utf8)
        let bgFirstBytes = Data("background-first-p2-bytes".utf8)
        let bgPromotedBytes = Data("background-promoted-p2-bytes".utf8)
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "clientReady", from: root)

        let entry = try Self.signedExperience(
            experienceId: "exp_univ_8814_queued",
            planBytes: planBytes,
            assets: [
                ("assets/blocker.bin", "image", "assets/blocker.bin", "image/png", blockerBytes),
                ("assets/bg_first.bin", "image", "assets/bg_first.bin", "image/png", bgFirstBytes),
                ("assets/bg_promoted.bin", "image", "assets/bg_promoted.bin", "image/png", bgPromotedBytes),
            ]
        )
        let publication = try XCTUnwrap(
            PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )

        let hostName = "univ8814-queued-\(UUID().uuidString.lowercased()).test"
        let controller = P34ChunkedAssetController(
            payloads: [
                "assets/blocker.bin": blockerBytes,
                "assets/bg_first.bin": bgFirstBytes,
                "assets/bg_promoted.bin": bgPromotedBytes,
            ],
            pausedPaths: ["assets/blocker.bin", "assets/bg_promoted.bin"]
        )
        P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
        defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let urlSession = URLSession(configuration: sessionConfig)
        defer { urlSession.invalidateAndCancel() }

        let filesDir = tempDir.appendingPathComponent("univ8814-queued-files", isDirectory: true)
        let files = PrimerFiles(directory: filesDir, session: urlSession)
        let scheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let byteSource = PrimerByteSource(
            publication: publication,
            base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
            files: files,
            scheduler: scheduler,
            asking: { _ in }
        )

        // Hold the single P0 slot so both P2 requests queue in `pendingPrefetch` in FIFO order.
        let blockerTask = Task {
            try await byteSource.bytes(for: "assets/blocker.bin", priority: .critical)
        }
        await controller.waitForFirstChunk("assets/blocker.bin")

        let bgFirstTask = Task {
            try await byteSource.bytes(for: "assets/bg_first.bin", priority: .prefetch)
        }
        let waitFirstDeadline = Date().addingTimeInterval(3.0)
        while await scheduler.stats().pendingP2 < 1, Date() < waitFirstDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        let bgPromotedTask = Task {
            try await byteSource.bytes(for: "assets/bg_promoted.bin", priority: .prefetch)
        }
        let waitSecondDeadline = Date().addingTimeInterval(3.0)
        while await scheduler.stats().pendingP2 < 2, Date() < waitSecondDeadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        // Cooperatively promote `bg_promoted.bin` (queued 2nd) from P2 -> P0.
        XCTAssertTrue(byteSource.promote(for: "assets/bg_promoted.bin", to: .critical))
        let promoQueueDeadline = Date().addingTimeInterval(3.0)
        while Date() < promoQueueDeadline {
            let s = await scheduler.stats()
            if s.pendingP0 == 1 && s.pendingP2 == 1 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let queuedStats = await scheduler.stats()
        XCTAssertEqual(queuedStats.pendingP0, 1, "Promoted queued P2 item must move into pendingP0")
        XCTAssertEqual(queuedStats.pendingP2, 1, "Unpromoted P2 item must remain in pendingP2")

        // Release blocker -> `bg_promoted.bin` must dispatch ahead of `bg_first.bin` at highPriority!
        controller.release("assets/blocker.bin")
        let blockerResult = try await blockerTask.value
        XCTAssertEqual(blockerResult, blockerBytes)

        await controller.waitForFirstChunk("assets/bg_promoted.bin")
        XCTAssertEqual(
            controller.requestCount(for: "assets/bg_first.bin"),
            0,
            "Unpromoted P2 item must remain paused while promoted P0 item transfers"
        )
        XCTAssertEqual(
            controller.initialPriority(for: "assets/bg_promoted.bin"),
            URLSessionTask.highPriority,
            "Promoted queued item must start its URLSessionTask directly at highPriority"
        )

        controller.release("assets/bg_promoted.bin")
        let promotedResult = try await bgPromotedTask.value
        let firstResult = try await bgFirstTask.value
        XCTAssertEqual(promotedResult, bgPromotedBytes)
        XCTAssertEqual(firstResult, bgFirstBytes)
        XCTAssertEqual(
            controller.recordedRequestOrder(),
            ["assets/blocker.bin", "assets/bg_promoted.bin", "assets/bg_first.bin"],
            "Promoted queued P2 item must dispatch strictly ahead of earlier-queued P2 item"
        )
        XCTAssertEqual(controller.requestCount(for: "assets/bg_promoted.bin"), 1)
        XCTAssertEqual(controller.requestCount(for: "assets/bg_first.bin"), 1)
        XCTAssertEqual(controller.cancelCount(for: "assets/bg_promoted.bin"), 0)

        await files.close()
    }

    func testBatchPromotionNeverPreemptsSiblingsAndRetireFetchScopesPendingPromotions() async throws {
        let root = try Self.loadVectorsRoot()
        let (planBytes, _) = try Self.loadPlanData(named: "clientReady", from: root)

        // 1. Repeatedly promote a 3-asset batch (2 active P2 + 1 queued P2 under
        //    maxPrefetch == 2) atomically via `promoteBatch`: ZERO sibling HTTP
        //    cancellations or restarts across all 20 trials.
        for trial in 0..<20 {
            let aBytes = Data("batch-a-\(trial)-payload-bytes".utf8)
            let bBytes = Data("batch-b-\(trial)-payload-bytes".utf8)
            let cBytes = Data("batch-c-\(trial)-payload-bytes".utf8)
            let paths = ["assets/a.bin", "assets/b.bin", "assets/c.bin"]

            let entry = try Self.signedExperience(
                experienceId: "exp_univ_8814_batch_\(trial)",
                planBytes: planBytes,
                assets: [
                    ("assets/a.bin", "image", "assets/a.bin", "image/png", aBytes),
                    ("assets/b.bin", "image", "assets/b.bin", "image/png", bBytes),
                    ("assets/c.bin", "image", "assets/c.bin", "image/png", cBytes),
                ]
            )
            let publication = try XCTUnwrap(
                PrimerPublication(syncEntry: entry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
            )
            let hostName = "univ8814-batch-\(trial)-\(UUID().uuidString.lowercased()).test"
            let controller = P34ChunkedAssetController(
                payloads: ["assets/a.bin": aBytes, "assets/b.bin": bBytes, "assets/c.bin": cBytes],
                pausedPaths: Set(paths)
            )
            P34ChunkedAssetURLProtocol.register(controller, forHost: hostName)
            defer { P34ChunkedAssetURLProtocol.unregister(host: hostName) }

            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
            let urlSession = URLSession(configuration: sessionConfig)
            defer { urlSession.invalidateAndCancel() }

            let filesDir = tempDir.appendingPathComponent("univ8814-batch-\(trial)", isDirectory: true)
            let files = PrimerFiles(directory: filesDir, session: urlSession)
            let scheduler = PrimerMediaScheduler(maxCritical: 4, maxVisible: 4, maxPrefetch: 2)
            let byteSource = PrimerByteSource(
                publication: publication,
                base: try XCTUnwrap(URL(string: "https://\(hostName)/")),
                files: files,
                scheduler: scheduler,
                asking: { _ in }
            )

            let idA = UUID()
            let idB = UUID()
            let idC = UUID()
            let tA = Task {
                try await NuxMachineAssetFetchContext.$fetchID.withValue(idA) {
                    try await byteSource.bytes(for: "assets/a.bin", priority: .prefetch)
                }
            }
            let tB = Task {
                try await NuxMachineAssetFetchContext.$fetchID.withValue(idB) {
                    try await byteSource.bytes(for: "assets/b.bin", priority: .prefetch)
                }
            }
            let tC = Task {
                try await NuxMachineAssetFetchContext.$fetchID.withValue(idC) {
                    try await byteSource.bytes(for: "assets/c.bin", priority: .prefetch)
                }
            }

            await controller.waitForFirstChunkCount(2)
            let preDeadline = Date().addingTimeInterval(3.0)
            while Date() < preDeadline {
                let s = await scheduler.stats()
                if s.activeP2 == 2 && s.pendingP2 == 1 { break }
                try await Task.sleep(nanoseconds: 2_000_000)
            }

            let promotedIDs = byteSource.promoteBatch([
                NuxMachineAssetPromotion(path: "assets/a.bin", fetchID: idA, priority: .critical),
                NuxMachineAssetPromotion(path: "assets/b.bin", fetchID: idB, priority: .critical),
                NuxMachineAssetPromotion(path: "assets/c.bin", fetchID: idC, priority: .visible),
            ])
            XCTAssertEqual(promotedIDs, Set([idA, idB, idC]))
            await controller.waitForFirstChunkCount(3)

            for path in paths {
                controller.release(path)
            }
            let rA = try await tA.value
            let rB = try await tB.value
            let rC = try await tC.value
            XCTAssertEqual(rA, aBytes)
            XCTAssertEqual(rB, bBytes)
            XCTAssertEqual(rC, cBytes)
            byteSource.retireFetch(fetchID: idA)
            byteSource.retireFetch(fetchID: idB)
            byteSource.retireFetch(fetchID: idC)

            for path in paths {
                XCTAssertEqual(controller.requestCount(for: path), 1, "trial \(trial) \(path) must have 1 HTTP request")
                XCTAssertEqual(controller.cancelCount(for: path), 0, "trial \(trial) \(path) must never be preempted by sibling")
            }
            await files.close()
        }

        // 2. A late promotion targeting an already-completed fetchID (retired via
        //    `retireFetch(fetchID:)`) must NEVER leak foreground priority into a
        //    subsequent unrelated `.prefetch` for the same path.
        let blockerBytes = Data("retire-blocker-bytes".utf8)
        let targetBytes = Data("retire-target-bytes".utf8)
        let retireEntry = try Self.signedExperience(
            experienceId: "exp_univ_8814_retire",
            planBytes: planBytes,
            assets: [
                ("assets/blocker.bin", "image", "assets/blocker.bin", "image/png", blockerBytes),
                ("assets/target.bin", "image", "assets/target.bin", "image/png", targetBytes),
            ]
        )
        let retirePublication = try XCTUnwrap(
            PrimerPublication(syncEntry: retireEntry, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        )
        let retireHost = "univ8814-retire-\(UUID().uuidString.lowercased()).test"
        let retireController = P34ChunkedAssetController(
            payloads: ["assets/blocker.bin": blockerBytes, "assets/target.bin": targetBytes],
            pausedPaths: ["assets/blocker.bin", "assets/target.bin"]
        )
        P34ChunkedAssetURLProtocol.register(retireController, forHost: retireHost)
        defer { P34ChunkedAssetURLProtocol.unregister(host: retireHost) }

        let retireConfig = URLSessionConfiguration.ephemeral
        retireConfig.protocolClasses = [P34ChunkedAssetURLProtocol.self]
        let retireSession = URLSession(configuration: retireConfig)
        defer { retireSession.invalidateAndCancel() }

        let retireFiles = PrimerFiles(
            directory: tempDir.appendingPathComponent("univ8814-retire-files", isDirectory: true),
            session: retireSession
        )
        let retireScheduler = PrimerMediaScheduler(maxCritical: 1, maxVisible: 1, maxPrefetch: 1)
        let retireByteSource = PrimerByteSource(
            publication: retirePublication,
            base: try XCTUnwrap(URL(string: "https://\(retireHost)/")),
            files: retireFiles,
            scheduler: retireScheduler,
            asking: { _ in }
        )

        // Simulate a late promotion for an already-ended fetchID followed by retirement.
        let staleFetchID = UUID()
        _ = retireByteSource.promoteBatch([
            NuxMachineAssetPromotion(path: "assets/target.bin", fetchID: staleFetchID, priority: .critical)
        ])
        retireByteSource.retireFetch(fetchID: staleFetchID)

        // Hold P0 with `blocker.bin` and start a brand-new `.prefetch` for `target.bin`
        // with a fresh fetchID: it MUST queue in pendingP2 (never inherit `.critical`)!
        let blockerTask = Task {
            try await retireByteSource.bytes(for: "assets/blocker.bin", priority: .critical)
        }
        await retireController.waitForFirstChunk("assets/blocker.bin")

        let freshFetchID = UUID()
        let freshPrefetch = Task {
            try await NuxMachineAssetFetchContext.$fetchID.withValue(freshFetchID) {
                try await retireByteSource.bytes(for: "assets/target.bin", priority: .prefetch)
            }
        }
        let waitPendingP2 = Date().addingTimeInterval(3.0)
        while await retireScheduler.stats().pendingP2 < 1, Date() < waitPendingP2 {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let whileBlocked = await retireScheduler.stats()
        XCTAssertEqual(whileBlocked.pendingP2, 1, "Fresh .prefetch after retired stale promotion must stay in pendingP2")
        XCTAssertEqual(whileBlocked.pendingP0, 0, "Stale retired fetchID promotion must not leak into pendingP0")
        XCTAssertEqual(retireController.requestCount(for: "assets/target.bin"), 0)

        retireController.release("assets/blocker.bin")
        _ = try await blockerTask.value
        await retireController.waitForFirstChunk("assets/target.bin")
        XCTAssertEqual(retireController.currentTaskPriority(for: "assets/target.bin"), URLSessionTask.lowPriority)

        // A delayed PrimerFiles HTTP priority boost from a retired waiterID MUST
        // be rejected and leave the replacement P2 transfer at lowPriority!
        await retireFiles.promoteTransferPriority(
            sha256: Self.sha256Hex(targetBytes),
            waiterID: UUID(),
            to: URLSessionTask.highPriority
        )
        XCTAssertEqual(
            retireController.currentTaskPriority(for: "assets/target.bin"),
            URLSessionTask.lowPriority,
            "Stale waiterID HTTP boost must not elevate an unrelated replacement transfer"
        )

        retireController.release("assets/target.bin")
        let freshResult = try await freshPrefetch.value
        XCTAssertEqual(freshResult, targetBytes)
        retireByteSource.retireFetch(fetchID: freshFetchID)
        await retireFiles.close()
    }

    // MARK: - Helpers

    private func captureSemanticTap(
        edge: NuxMachineEdge,
        shown: NuxMachineShown,
        label: String,
        now: Int64
    ) async throws -> NuxMachineSemanticTap {
        let maybePlayer = await edge.screen(for: shown)
        let player = try XCTUnwrap(maybePlayer)
        try await player.setLayoutSize(width: 390, height: 844)
        _ = try await player.resize(pixelWidth: 390, pixelHeight: 844)
        _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: now)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let drawableOpt: NuxieNativeDrawable? = await MainActor.run {
            let layer = CAMetalLayer()
            layer.device = device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = false
            layer.drawableSize = CGSize(width: 390, height: 844)
            layer.maximumDrawableCount = 2
            layer.allowsNextDrawableTimeout = true
            return layer.nextDrawable().map(NuxieNativeDrawable.init)
        }
        let drawable = try XCTUnwrap(drawableOpt)
        let renderedGate = P34Gate()
        let rendered = try await player.renderFrame(
            layoutScaleFactor: 1.0,
            drawable: .available(drawable),
            clearColor: 0x00000000,
            capturesSemantics: true,
            completion: { Task { await renderedGate.open() } }
        )
        await renderedGate.wait()
        let semantics = try XCTUnwrap(rendered.semantics)
        let node = try XCTUnwrap(
            semantics.tree.nodes.first(where: { $0.label == label }),
            "Expected semantic node '\(label)' in \(semantics.tree.nodes.map(\.label))"
        )
        return NuxMachineSemanticTap(captureID: semantics.id, nodeID: node.id)
    }

    private func seedWarmCache(
        storagePath: URL,
        apiKey: String,
        endpoint: URL,
        distinctId: String,
        published: SyncPublished,
        etag: String,
        planSha: String,
        planBytes: Data
    ) async throws {
        let dbURL = PrimerInstall.syncDatabaseURL(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: distinctId,
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let seedInstallId = await seedStore.installState().installId
        _ = try await seedStore.applyPublished(published, etag: etag, installId: seedInstallId)
        await seedStore.close()

        let primerDir = PrimerInstall.directory(storagePath: storagePath, apiKey: apiKey, endpoint: endpoint)
        let seedFiles = PrimerFiles(directory: primerDir, session: .shared)
        _ = try await seedFiles.ingestVerifiedBlob(sha256: planSha, bytes: planBytes, expectedSize: planBytes.count)
        await seedFiles.close()
    }
    #endif
}

// MARK: - Test Doubles

private final class P34LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }

    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

private actor P34Gate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func reset() {
        isOpen = false
    }

    private func cancelWaiter(_ id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }

    func wait() async {
        guard !isOpen, !Task.isCancelled else { return }
        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isOpen || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[waiterId] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterId) }
        }
    }
}

private actor P34MockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL = URL(string: "https://sdk.nuxie.dev")!

    private let syncHandler: @Sendable (SyncRequest, URL?) async throws -> SyncResponse

    init(
        apiKey: String,
        syncHandler: @escaping @Sendable (SyncRequest, URL?) async throws -> SyncResponse
    ) {
        self.apiKey = apiKey
        self.syncHandler = syncHandler
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        try await syncHandler(request, baseURL)
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date())
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        throw NuxieSyncApiError.notFound(message: "unused")
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: nil)
    }
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
private struct P34NoopStore: NuxMachineStore {
    func perform(_ call: NuxMachineCall) -> Task<NuxMachineReply, any Error> {
        Task { throw NuxMachineStoreFault.unknownExtern(call.externName) }
    }
}

private final class P34ScopedByteSource: NuxMachineByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private var syncCachedFiles: [String: Data]
    private let asyncFiles: [String: Data]
    private var syncLookups: [String] = []
    private var requestHistory: [(path: String, priority: NuxMachineAssetPriority)] = []
    private var requestWaiters: [(path: String, priority: NuxMachineAssetPriority?, continuation: CheckedContinuation<Void, Never>)] = []
    private var gates: [String: P34Gate] = [:]
    private var failNextPaths: Set<String> = []

    init(syncCachedFiles: [String: Data], asyncFiles: [String: Data]) {
        self.syncCachedFiles = syncCachedFiles
        self.asyncFiles = asyncFiles
        for key in asyncFiles.keys {
            gates[key] = P34Gate()
        }
    }

    func syncLookupPaths() -> [String] {
        lock.withLock { syncLookups }
    }

    func removeFromSyncCache(_ path: String) {
        lock.withLock { _ = syncCachedFiles.removeValue(forKey: path) }
    }

    func resetGate(_ path: String) async {
        let oldGate: P34Gate? = lock.withLock {
            let previous = gates[path]
            gates[path] = P34Gate()
            return previous
        }
        await oldGate?.open()
    }

    func failNext(_ path: String) async {
        lock.withLock { _ = failNextPaths.insert(path) }
    }

    func release(_ path: String) async {
        let gate = lock.withLock { gates[path] }
        await gate?.open()
    }

    func lastRequestedPriority(for path: String) -> NuxMachineAssetPriority? {
        lock.withLock { requestHistory.last(where: { $0.path == path })?.priority }
    }

    func waitUntilRequested(_ path: String, priority: NuxMachineAssetPriority? = nil) async {
        let already: Bool = lock.withLock {
            requestHistory.contains { $0.path == path && (priority == nil || $0.priority == priority) }
        }
        guard !already else { return }
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if requestHistory.contains(where: { $0.path == path && (priority == nil || $0.priority == priority) }) {
                    return true
                }
                requestWaiters.append((path: path, priority: priority, continuation: continuation))
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func cachedBytesSync(for path: String, maxBytes: Int) -> Data? {
        cachedBytesSyncWithCost(for: path, maxBytes: maxBytes).data
    }

    func cachedBytesSyncWithCost(for path: String, maxBytes: Int) -> (data: Data?, bytesRead: Int) {
        lock.withLock {
            syncLookups.append(path)
            guard let data = syncCachedFiles[path], data.count <= maxBytes else {
                return (nil, 0)
            }
            return (data, data.count)
        }
    }

    func bytes(for path: String) async throws -> Data {
        try await bytes(for: path, priority: .critical)
    }

    func bytes(for path: String, priority: NuxMachineAssetPriority) async throws -> Data {
        let (gate, matchedWaiters): (P34Gate?, [CheckedContinuation<Void, Never>]) = lock.withLock {
            requestHistory.append((path: path, priority: priority))
            var resumed: [CheckedContinuation<Void, Never>] = []
            var remaining: [(path: String, priority: NuxMachineAssetPriority?, continuation: CheckedContinuation<Void, Never>)] = []
            for waiter in requestWaiters {
                if waiter.path == path && (waiter.priority == nil || waiter.priority == priority) {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            requestWaiters = remaining
            return (gates[path], resumed)
        }
        for waiter in matchedWaiters { waiter.resume() }
        await gate?.wait()
        try Task.checkCancellation()
        let shouldFail: Bool = lock.withLock { failNextPaths.remove(path) != nil }
        if shouldFail {
            throw URLError(.notConnectedToInternet)
        }
        guard let data = asyncFiles[path] else {
            throw NuxMachineByteSourceFault.noFile(path)
        }
        return data
    }
}

private final class P34ChunkedAssetController: @unchecked Sendable {
    fileprivate final class StreamState: @unchecked Sendable {
        let path: String
        let payload: Data
        let splitIndex: Int
        weak var urlProtocol: URLProtocol?
        weak var task: URLSessionTask?
        var completedNormally = false
        var stopped = false

        init(path: String, payload: Data, urlProtocol: URLProtocol, task: URLSessionTask?) {
            self.path = path
            self.payload = payload
            self.splitIndex = max(1, payload.count / 2)
            self.urlProtocol = urlProtocol
            self.task = task
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.nuxie.test.p34-chunked-http")
    private let payloads: [String: Data]
    private let pausedPaths: Set<String>
    private var requestCounts: [String: Int] = [:]
    private var cancelCounts: [String: Int] = [:]
    private var requestOrder: [String] = []
    private var initialPriorities: [String: Float] = [:]
    private var activeStreams: [String: [StreamState]] = [:]
    private var firstChunkCounts: [String: Int] = [:]

    init(payloads: [String: Data], pausedPaths: Set<String>) {
        self.payloads = payloads
        self.pausedPaths = pausedPaths
    }

    func firstChunkCount(for path: String) -> Int {
        lock.withLock { firstChunkCounts[path] ?? 0 }
    }

    func requestCount(for path: String) -> Int {
        lock.withLock { requestCounts[path] ?? 0 }
    }

    func cancelCount(for path: String) -> Int {
        lock.withLock { cancelCounts[path] ?? 0 }
    }

    func recordedRequestOrder() -> [String] {
        lock.withLock { requestOrder }
    }

    func initialPriority(for path: String) -> Float? {
        lock.withLock { initialPriorities[path] }
    }

    func pathsWithFirstChunk() -> Set<String> {
        lock.withLock { Set(firstChunkCounts.keys) }
    }

    func currentTaskPriority(for path: String) -> Float? {
        lock.withLock { activeStreams[path]?.last?.task?.priority }
    }

    func waitForPriority(_ path: String, atLeast expected: Float) async -> Bool {
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let current = currentTaskPriority(for: path), current >= expected - 0.001 {
                return true
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return (currentTaskPriority(for: path) ?? -1) >= expected - 0.001
    }

    func waitForFirstChunk(_ path: String, timeout: TimeInterval = 5.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ (firstChunkCounts[path] ?? 0) > 0 }) {
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out waiting for first HTTP chunk of \(path)")
    }

    func waitForFirstChunkCount(_ target: Int, timeout: TimeInterval = 5.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ firstChunkCounts.count >= target }) {
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out waiting for \(target) first HTTP chunks; got \(pathsWithFirstChunk())")
    }

    func waitForCancellation(_ path: String, timeout: TimeInterval = 5.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if lock.withLock({ (cancelCounts[path] ?? 0) > 0 }) {
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out waiting for HTTP cancellation of \(path)")
    }

    func release(_ path: String) {
        let streams: [StreamState] = lock.withLock { activeStreams[path] ?? [] }
        for stream in streams {
            queue.async { [self] in
                let shouldSend: Bool = lock.withLock {
                    guard !stream.stopped, !stream.completedNormally else { return false }
                    stream.completedNormally = true
                    return true
                }
                guard shouldSend, let proto = stream.urlProtocol else { return }
                let remainder = stream.payload.dropFirst(stream.splitIndex)
                if !remainder.isEmpty {
                    let stillActive = lock.withLock { !stream.stopped }
                    guard stillActive else { return }
                    proto.client?.urlProtocol(proto, didLoad: Data(remainder))
                }
                let stillActive = lock.withLock { !stream.stopped }
                guard stillActive else { return }
                proto.client?.urlProtocolDidFinishLoading(proto)
            }
        }
    }

    func fail(_ path: String, error: Error) {
        let streams: [StreamState] = lock.withLock { activeStreams[path] ?? [] }
        for stream in streams {
            queue.async { [self] in
                let shouldSend: Bool = lock.withLock {
                    guard !stream.stopped, !stream.completedNormally else { return false }
                    stream.completedNormally = true
                    return true
                }
                guard shouldSend, let proto = stream.urlProtocol else { return }
                proto.client?.urlProtocol(proto, didFailWithError: error)
            }
        }
    }

    fileprivate func prepare(_ proto: URLProtocol) -> (stream: StreamState, url: URL, shouldPause: Bool)? {
        guard let url = proto.request.url else {
            proto.client?.urlProtocol(proto, didFailWithError: URLError(.badURL))
            return nil
        }
        let path = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        guard let payload = payloads[path] else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocolDidFinishLoading(proto)
            return nil
        }
        let stream = StreamState(path: path, payload: payload, urlProtocol: proto, task: proto.task)
        let shouldPause = pausedPaths.contains(path)
        lock.withLock {
            requestCounts[path, default: 0] += 1
            requestOrder.append(path)
            if initialPriorities[path] == nil, let priority = proto.task?.priority {
                initialPriorities[path] = priority
            }
            activeStreams[path, default: []].append(stream)
        }
        return (stream, url, shouldPause)
    }

    fileprivate func beginStreaming(_ stream: StreamState, url: URL, shouldPause: Bool) {
        queue.async { [self] in
            let shouldSend: Bool = lock.withLock { !stream.stopped }
            guard shouldSend, let activeProto = stream.urlProtocol else { return }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(stream.payload.count)"]
            )!
            activeProto.client?.urlProtocol(activeProto, didReceive: response, cacheStoragePolicy: .notAllowed)
            if shouldPause {
                let stillActive = lock.withLock { !stream.stopped }
                guard stillActive else { return }
                let firstHalf = Data(stream.payload.prefix(stream.splitIndex))
                activeProto.client?.urlProtocol(activeProto, didLoad: firstHalf)
                lock.withLock {
                    firstChunkCounts[stream.path, default: 0] += 1
                }
            } else {
                let shouldFinish: Bool = lock.withLock {
                    guard !stream.stopped else { return false }
                    stream.completedNormally = true
                    return true
                }
                guard shouldFinish else { return }
                activeProto.client?.urlProtocol(activeProto, didLoad: stream.payload)
                let stillActive = lock.withLock { !stream.stopped }
                guard stillActive else { return }
                activeProto.client?.urlProtocolDidFinishLoading(activeProto)
            }
        }
    }

    fileprivate func stop(_ stream: StreamState) {
        lock.withLock {
            guard !stream.stopped else { return }
            stream.stopped = true
            if var list = activeStreams[stream.path] {
                list.removeAll { $0 === stream }
                activeStreams[stream.path] = list
            }
            if !stream.completedNormally {
                cancelCounts[stream.path, default: 0] += 1
            }
        }
    }
}

private final class P34ChunkedAssetURLProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var controllers: [String: P34ChunkedAssetController] = [:]

    private let stateLock = NSLock()
    private var controller: P34ChunkedAssetController?
    private var stream: P34ChunkedAssetController.StreamState?

    static func register(_ controller: P34ChunkedAssetController, forHost host: String) {
        registryLock.withLock { controllers[host] = controller }
    }

    static func unregister(host: String) {
        registryLock.withLock { _ = controllers.removeValue(forKey: host) }
    }

    private static func controller(for url: URL?) -> P34ChunkedAssetController? {
        guard let host = url?.host else { return nil }
        return registryLock.withLock { controllers[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        controller(for: request.url) != nil
    }

    override class func canInit(with task: URLSessionTask) -> Bool {
        controller(for: task.currentRequest?.url ?? task.originalRequest?.url) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let controller = Self.controller(for: request.url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        guard let prepared = controller.prepare(self) else { return }
        stateLock.withLock {
            self.controller = controller
            self.stream = prepared.stream
        }
        controller.beginStreaming(prepared.stream, url: prepared.url, shouldPause: prepared.shouldPause)
    }

    override func stopLoading() {
        let pair: (P34ChunkedAssetController?, P34ChunkedAssetController.StreamState?) = stateLock.withLock {
            defer {
                self.controller = nil
                self.stream = nil
            }
            return (self.controller, self.stream)
        }
        if let controller = pair.0, let stream = pair.1 {
            controller.stop(stream)
        }
    }
}
#endif
