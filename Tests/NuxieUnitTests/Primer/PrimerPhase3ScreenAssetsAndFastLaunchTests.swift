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

    // MARK: - Helpers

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
#endif
