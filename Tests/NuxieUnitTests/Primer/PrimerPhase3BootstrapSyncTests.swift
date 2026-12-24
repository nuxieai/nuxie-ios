import CryptoKit
import Foundation
import SQLite3
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport
#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
@testable import NuxMachine
import UIKit
#endif

final class PrimerPhase3BootstrapSyncTests: XCTestCase {
    private static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    private static let devSeed = Data(repeating: 0x42, count: 32)
    private static let testDevTrustRoots: [PrimerPinnedPublicKey] = PrimerTrustRoots.keys(for: .development)

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-p3-2-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
                        signedAt: "2026-12-14T00:00:00Z",
                        signature: sig.base64EncodedString()
                    ),
                ]
            )
        )
    }

    private static func makeInlineGzipBlob(for rawBytes: Data) throws -> SyncInlineBlob {
        let gz = try rawBytes.gzipped()
        return SyncInlineBlob(
            encoding: "gzip",
            rawSizeBytes: rawBytes.count,
            dataBase64: gz.base64EncodedString()
        )
    }

    // MARK: - 1. Single Cold Bootstrap Request + Pre-Publish Inline Blob Ingestion

    func testColdLaunchUsesSingleBootstrapSyncWithZeroEdgeCallsAndIngestsBlobsBeforePublish() async throws {
        let planBytes = Data("compiled-plan-binary-payload-v1".utf8)
        let scriptBytes = Data("export function onTap() { return 42; }".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let scriptSha = Self.sha256Hex(scriptBytes)

        let entry = try Self.signedExperience(
            experienceId: "exp_cold_bootstrap",
            planBytes: planBytes,
            assets: [
                (
                    path: "scripts/app.js",
                    kind: "script",
                    key: "assets/scripts/app.js",
                    contentType: "application/javascript",
                    bytes: scriptBytes
                ),
            ]
        )
        let published = SyncPublished(
            tag: "tag-cold-1",
            experiences: [entry],
            countedEvents: ["onboarding_started"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let blobs: [String: SyncInlineBlob] = [
            planSha: try Self.makeInlineGzipBlob(for: planBytes),
            scriptSha: try Self.makeInlineGzipBlob(for: scriptBytes),
        ]

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_bootstrap",
            syncHandler: { request, _ in
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [
                        "exp_cold_bootstrap": SyncPlanAnswer(plan: planSha, answer: "00"),
                    ],
                    published: published,
                    assetBaseUrl: "https://cdn.nuxie.dev",
                    blobs: blobs
                )
            }
        )

        let metrics = PrimerStartupMetrics()
        let config = NuxieConfiguration(apiKey: "pk_test_bootstrap")
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("cold-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = BootstrapNoopRunner()

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.startupMetrics = metrics
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )

        // Observe stateUpdates BEFORE starting to verify inline blobs are already on disk
        // at the exact moment `published` is published to subscribers.
        let blobsPresentAtPublish = BootstrapLockedBox<(plan: Bool, script: Bool)?>(nil)
        let stream = await core.syncCoordinator.stateUpdates(replayCurrent: false)
        let observerTask = Task {
            for await snap in stream {
                if snap.published?.experiences.isEmpty == false {
                    let planOnDisk = core.primerFiles.storedVerifiedSync(sha256: planSha, expectedSize: planBytes.count) == planBytes
                    let scriptOnDisk = core.primerFiles.storedVerifiedSync(sha256: scriptSha, expectedSize: scriptBytes.count) == scriptBytes
                    blobsPresentAtPublish.set((plan: planOnDisk, script: scriptOnDisk))
                    break
                }
            }
        }

        core.start()

        let deadline = Date().addingTimeInterval(5)
        while blobsPresentAtPublish.get() == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        observerTask.cancel()

        // Allow brief settle window to verify no stray 2nd sync or GET /v1/published fires.
        try await Task.sleep(nanoseconds: 100_000_000)

        let observed = try XCTUnwrap(blobsPresentAtPublish.get(), "Expected published snapshot after bootstrap sync")
        XCTAssertTrue(observed.plan, "Inline plan.bin must be written into PrimerFiles BEFORE published is emitted")
        XCTAssertTrue(observed.script, "Inline small code blob must be written into PrimerFiles BEFORE published is emitted")

        let syncRequests = await api.syncRequests
        let edgeCount = await api.fetchPublishedCount
        XCTAssertEqual(syncRequests.count, 1, "Cold launch must execute exactly 1 bootstrap POST /v1/sync")
        XCTAssertEqual(edgeCount, 0, "Healthy cold launch must NOT fire parallel GET /v1/published")

        let firstReq = try XCTUnwrap(syncRequests.first)
        XCTAssertTrue(firstReq.open)
        XCTAssertEqual(firstReq.have, [])
        XCTAssertNil(firstReq.revision)
        XCTAssertEqual(firstReq.bootstrap?.platform, "ios")
        XCTAssertEqual(firstReq.bootstrap?.haveBlobs, [])
        XCTAssertEqual(firstReq.bootstrap?.inlineBudgetBytes, 262_144)
        XCTAssertEqual(firstReq.bootstrap?.acceptBlobEncodings, ["gzip"])

        metrics.recordScreen1Opened()
        metrics.recordFirstVblankPainted()
        XCTAssertEqual(metrics.snapshot().syncRoundTripsBeforePaint, 1)

        let state = await core.syncCoordinator.currentState()
        XCTAssertFalse(state.answersOmittedHave)
        XCTAssertEqual(state.answersSyncSequence, 1)
        XCTAssertEqual(state.answers["exp_cold_bootstrap"]?.plan, planSha)

        await core.shutdown()
    }

    // MARK: - 2. Degraded 503 Origin Outage Fallback to GET /v1/published

    func testOrigin503OutagePreservesDegradedGetPublishedFallback() async throws {
        let planBytes = Data("edge-fallback-plan".utf8)
        let entry = try Self.signedExperience(experienceId: "exp_edge_fallback", planBytes: planBytes)
        let edgePublished = SyncPublished(
            tag: "tag-edge-outage",
            experiences: [entry],
            countedEvents: ["outage_event"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_outage",
            syncHandler: { _, _ in
                throw NuxieSyncApiError.serviceUnavailable(retryAfter: 60, message: "origin down")
            },
            publishedHandler: { _ in
                .modified(edgePublished, etag: "\"tag-edge-outage\"")
            }
        )

        let config = NuxieConfiguration(apiKey: "pk_test_outage")
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("outage-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = BootstrapNoopRunner()

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let deadline = Date().addingTimeInterval(5)
        while await core.syncCoordinator.currentState().published?.experiences.isEmpty ?? true,
              Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let state = await core.syncCoordinator.currentState()
        XCTAssertEqual(state.published?.experiences.map(\.experience), ["exp_edge_fallback"])
        let edgeCount = await api.fetchPublishedCount
        XCTAssertEqual(edgeCount, 1, "503 origin outage must fall back to Edge GET /v1/published")

        await core.shutdown()
    }

    // MARK: - 3. Fail-Closed Inline Blob Ingestion (Tampered SHA, Gzip Bomb, Unreferenced, Conflicts)

    func testInlineBlobIngestorFailsClosedOnTamperedHashGzipBombUnreferencedAndConflicts() async throws {
        let validPlan = Data("valid-plan-content-for-ingestor".utf8)
        let validPlanSha = Self.sha256Hex(validPlan)

        let tamperedExpected = Data("expected-asset-bytes-1234".utf8)
        let tamperedActual = Data("TAMPERED-asset-bytes-1234".utf8) // exact same byte count, different SHA-256
        let tamperedSha = Self.sha256Hex(tamperedExpected)

        let bombExpected = Data(repeating: 0x41, count: 64)
        let bombSha = Self.sha256Hex(bombExpected)
        let bombPayload = Data(repeating: 0x00, count: 2 * 1_024 * 1_024) // 2 MiB zeros -> tiny gzip bomb
        let bombGzip = try bombPayload.gzipped()

        let unreferencedBytes = Data("unreferenced-blob-data".utf8)
        let unreferencedSha = Self.sha256Hex(unreferencedBytes)

        let trailingBytes = Data("trailing-garbage-test-blob".utf8)
        let trailingSha = Self.sha256Hex(trailingBytes)
        var trailingGzip = try trailingBytes.gzipped()
        trailingGzip.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])

        let zlibBytes = Data("raw-zlib-not-gzip-blob".utf8)
        let zlibSha = Self.sha256Hex(zlibBytes)
        let rawZlib = try zlibBytes.gzipped(wBits: Gzip.maxWindowBits) // zlib header, NOT RFC 1952 gzip

        let badEncodingBytes = Data("bad-encoding-blob".utf8)
        let badEncodingSha = Self.sha256Hex(badEncodingBytes)

        let badBase64Bytes = Data("bad-base64-blob".utf8)
        let badBase64Sha = Self.sha256Hex(badBase64Bytes)

        // Two verified publications referencing the same hash with conflicting sizes -> must reject.
        let conflictBytes = Data("conflict-shared-blob".utf8)
        let conflictSha = Self.sha256Hex(conflictBytes)

        let entry1 = try Self.signedExperience(
            experienceId: "exp_1",
            planBytes: validPlan,
            assets: [
                ("assets/tampered.js", "script", "k/tampered", "application/javascript", tamperedExpected),
                ("assets/bomb.js", "script", "k/bomb", "application/javascript", bombExpected),
                ("assets/trailing.js", "script", "k/trailing", "application/javascript", trailingBytes),
                ("assets/zlib.js", "script", "k/zlib", "application/javascript", zlibBytes),
                ("assets/badenc.js", "script", "k/badenc", "application/javascript", badEncodingBytes),
                ("assets/badb64.js", "script", "k/badb64", "application/javascript", badBase64Bytes),
                ("assets/conflict.js", "script", "k/conflict", "application/javascript", conflictBytes),
            ]
        )
        // Build a 2nd verified publication with the SAME conflictSha but a mismatched sizeBytes.
        let conflictManifestObj: [String: Any] = [
            "schema": "nuxie.nux-publication.v1",
            "experienceId": "exp_2",
            "experienceVersionId": "ver_2",
            "versionNumber": 2,
            "environment": "test",
            "appPlatformId": "app_ios_test",
            "buildId": "bld_2",
            "plan": [
                "key": "plans/exp_2/plan.bin",
                "sha256": conflictSha,
                "sizeBytes": conflictBytes.count + 10,
            ],
            "assets": [],
        ]
        let conflictManifestBytes = try JSONSerialization.data(
            withJSONObject: conflictManifestObj,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Self.devSeed)
        let conflictSig = try privateKey.signature(for: PrimerBundleSignatureVerifier.buildSigningPayload(manifestBytes: conflictManifestBytes))
        let entry2 = SyncPublishedExperience(
            experience: "exp_2",
            version: "ver_2",
            manifestBytesBase64: conflictManifestBytes.base64EncodedString(),
            signature: PrimerSignatureEnvelope(
                manifestSha256: Self.sha256Hex(conflictManifestBytes),
                signatures: [
                    PrimerSignatureEntry(
                        algorithm: "ed25519",
                        keyId: Self.testOnlyDevKeyId,
                        signedAt: "2026-12-14T00:00:00Z",
                        signature: conflictSig.base64EncodedString()
                    ),
                ]
            )
        )

        let pub1 = try XCTUnwrap(PrimerPublication(syncEntry: entry1, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots))
        let pub2 = try XCTUnwrap(PrimerPublication(syncEntry: entry2, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots))

        let files = PrimerFiles(directory: tempDir.appendingPathComponent("ingestor-files", isDirectory: true), session: .shared)
        let blobs: [String: SyncInlineBlob] = [
            validPlanSha: try Self.makeInlineGzipBlob(for: validPlan),
            tamperedSha: try Self.makeInlineGzipBlob(for: tamperedActual),
            bombSha: SyncInlineBlob(encoding: "gzip", rawSizeBytes: bombExpected.count, dataBase64: bombGzip.base64EncodedString()),
            unreferencedSha: try Self.makeInlineGzipBlob(for: unreferencedBytes),
            trailingSha: SyncInlineBlob(encoding: "gzip", rawSizeBytes: trailingBytes.count, dataBase64: trailingGzip.base64EncodedString()),
            zlibSha: SyncInlineBlob(encoding: "gzip", rawSizeBytes: zlibBytes.count, dataBase64: rawZlib.base64EncodedString()),
            badEncodingSha: SyncInlineBlob(encoding: "br", rawSizeBytes: badEncodingBytes.count, dataBase64: try badEncodingBytes.gzipped().base64EncodedString()),
            badBase64Sha: SyncInlineBlob(encoding: "gzip", rawSizeBytes: badBase64Bytes.count, dataBase64: "not valid base64!!!"),
            conflictSha: try Self.makeInlineGzipBlob(for: conflictBytes),
        ]

        let ingested = await PrimerBootstrapBlobIngestor.ingest(
            blobs: blobs,
            verifiedPublications: [pub1, pub2],
            files: files
        )
        XCTAssertEqual(ingested, 1, "Only the single verified, unambiguous, valid blob must be ingested")
        XCTAssertEqual(files.storedVerifiedSync(sha256: validPlanSha, expectedSize: validPlan.count), validPlan)
        for rejected in [tamperedSha, bombSha, unreferencedSha, trailingSha, zlibSha, badEncodingSha, badBase64Sha, conflictSha] {
            XCTAssertNil(files.stored(rejected), "Rejected inline blob \(rejected) must never be written to PrimerFiles")
        }
    }

    // MARK: - 4. Deduplicated v2 Catalog Parsing (Manifest Omitted & Present) + Lossy Blobs

    func testDeduplicatedManifestBytesOnlySyncResponseParsesWithOrWithoutManifestSibling() throws {
        let planA = Data("plan-a-v2-dedup".utf8)
        let planB = Data("plan-b-legacy-sibling".utf8)
        let entryA = try Self.signedExperience(experienceId: "exp_dedup_only", planBytes: planA)
        let entryB = try Self.signedExperience(experienceId: "exp_with_manifest", planBytes: planB)
        let blobA = try Self.makeInlineGzipBlob(for: planA)
        let planASha = Self.sha256Hex(planA)

        let rawJSON = """
        {
          "taken": 0,
          "now": "2026-12-18T00:00:00.000000Z",
          "id": "anon_v2",
          "heard": "2026-12-18T00:00:00.000000Z",
          "revision": 3,
          "records": [],
          "answers": {},
          "published": {
            "tag": "tag-v2-dedup",
            "counted_events": ["ev_1"],
            "asset_base_url": "https://cdn.nuxie.dev",
            "experiences": [
              {
                "experience": "\(entryA.experience)",
                "version": "\(entryA.version)",
                "manifestBytesBase64": "\(entryA.manifestBytesBase64)",
                "signature": {
                  "schema": "\(entryA.signature.schema)",
                  "manifestSha256": "\(entryA.signature.manifestSha256)",
                  "signatures": [
                    {
                      "algorithm": "ed25519",
                      "keyId": "\(entryA.signature.signatures[0].keyId)",
                      "signedAt": "\(entryA.signature.signatures[0].signedAt)",
                      "signature": "\(entryA.signature.signatures[0].signature)"
                    }
                  ]
                }
              },
              {
                "experience": "\(entryB.experience)",
                "version": "\(entryB.version)",
                "manifest": {
                  "schema": "nuxie.nux-publication.v1",
                  "plan": { "key": "decoy", "sha256": "\(String(repeating: "0", count: 64))", "sizeBytes": 1 }
                },
                "manifestBytesBase64": "\(entryB.manifestBytesBase64)",
                "signature": {
                  "schema": "\(entryB.signature.schema)",
                  "manifestSha256": "\(entryB.signature.manifestSha256)",
                  "signatures": [
                    {
                      "algorithm": "ed25519",
                      "keyId": "\(entryB.signature.signatures[0].keyId)",
                      "signedAt": "\(entryB.signature.signatures[0].signedAt)",
                      "signature": "\(entryB.signature.signatures[0].signature)"
                    }
                  ]
                }
              }
            ]
          },
          "blobs": {
            "\(planASha)": {
              "encoding": "\(blobA.encoding)",
              "raw_size_bytes": \(blobA.rawSizeBytes),
              "data_b64": "\(blobA.dataBase64)"
            },
            "malformed_entry": {
              "encoding": "gzip"
            }
          }
        }
        """

        let rawData = Data(rawJSON.utf8)
        guard case .valid(let sanitized) = StrictJSONDuplicateKeyChecker.scanCatalog(in: rawData, insidePublishedObject: true) else {
            return XCTFail("Expected valid catalog scan")
        }
        let decoded = try SyncJSONCodec.makeDecoder().decode(SyncResponse.self, from: sanitized)
        let published = try XCTUnwrap(decoded.published)
        XCTAssertEqual(published.experiences.map(\.experience), ["exp_dedup_only", "exp_with_manifest"])
        XCTAssertFalse(published.hasDroppedEntries)

        // Verify both entries decode purely from signed `manifestBytesBase64` (ignoring sibling `manifest`).
        let verifiedPubs = published.experiences.compactMap {
            PrimerPublication(syncEntry: $0, defaultEnvironment: "test", trustedKeys: Self.testDevTrustRoots)
        }
        XCTAssertEqual(verifiedPubs.count, 2)
        XCTAssertEqual(verifiedPubs[0].plan.sha256, planASha)
        XCTAssertEqual(verifiedPubs[1].plan.sha256, Self.sha256Hex(planB))

        // Valid blob parsed; malformed blob entry dropped without failing SyncResponse decode.
        XCTAssertEqual(decoded.blobs?.count, 1)
        XCTAssertEqual(decoded.blobs?[planASha], blobA)
    }

    // MARK: - 5. Warm Launch `have_blobs` Cap (512) & Suppression

    func testWarmLaunchCollectsCachedHaveBlobsCappedAt512AndSendsOnLaunchSync() async throws {
        let storagePath = tempDir.appendingPathComponent("warm-have-blobs", isDirectory: true)
        let apiKey = "pk_test_warm_blobs"
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = BootstrapNoopRunner()
        let setupConfig = NuxieSetupConfiguration(from: config)
        let primerDir = PrimerInstall.directory(storagePath: storagePath, apiKey: apiKey, endpoint: setupConfig.apiEndpoint)
        let shaDir = primerDir.appendingPathComponent("sha256", isDirectory: true)
        try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)

        // Seed 530 valid 64-hex filenames (empty files — collection must NOT read file contents)
        // plus 2 invalid filenames that must be ignored.
        var allValidHashes: [String] = []
        for i in 0..<530 {
            let hash = String(format: "%064x", i)
            allValidHashes.append(hash)
            FileManager.default.createFile(atPath: shaDir.appendingPathComponent(hash).path, contents: Data())
        }
        FileManager.default.createFile(atPath: shaDir.appendingPathComponent("not-a-sha256").path, contents: Data())
        FileManager.default.createFile(atPath: shaDir.appendingPathComponent(String(repeating: "A", count: 64)).path, contents: Data())

        let firstValidHash = allValidHashes[0]
        let api = BootstrapMockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                // Server suppresses inline blobs already present in `have_blobs`.
                let sentHashes = Set(request.bootstrap?.haveBlobs ?? [])
                let suppressed = sentHashes.contains(firstValidHash)
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 5,
                    records: [],
                    answers: [:],
                    blobs: suppressed ? nil : [firstValidHash: SyncInlineBlob(encoding: "gzip", rawSizeBytes: 0, dataBase64: "")]
                )
            }
        )

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: setupConfig,
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        core.start()

        let deadline = Date().addingTimeInterval(5)
        while await api.syncRequests.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let requests = await api.syncRequests
        let firstReq = try XCTUnwrap(requests.first)
        let bootstrap = try XCTUnwrap(firstReq.bootstrap)
        XCTAssertEqual(bootstrap.platform, "ios")
        XCTAssertEqual(bootstrap.haveBlobs.count, 512, "have_blobs must be capped at 512 entries")
        XCTAssertEqual(bootstrap.haveBlobs, Array(allValidHashes.sorted().prefix(512)))
        XCTAssertEqual(bootstrap.inlineBudgetBytes, 262_144)
        XCTAssertEqual(bootstrap.acceptBlobEncodings, ["gzip"])
        let edgeCount = await api.fetchPublishedCount
        XCTAssertEqual(edgeCount, 0)

        await core.shutdown()
    }

    // MARK: - 6. Synchronous Warm Hydration & Tampering / Rotation Fail-Closed

    func testSynchronousWarmHydrationExposesVerifiedCatalogOnFrame0AndFailsClosedOnTamper() async throws {
        let dbURL = tempDir.appendingPathComponent("warm-hydrate.db")
        let planA = Data("warm-plan-a".utf8)
        let planB = Data("warm-plan-b".utf8)
        let entryA = try Self.signedExperience(experienceId: "exp_a", planBytes: planA)
        let entryB = try Self.signedExperience(experienceId: "exp_b", planBytes: planB)

        let initialStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_warm",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let installId = await initialStore.installState().installId
        _ = try await initialStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_warm",
                heard: Date(),
                revision: 7,
                records: [],
                answers: ["exp_a": SyncPlanAnswer(plan: Self.sha256Hex(planA), answer: "00")],
                published: SyncPublished(
                    tag: "tag-warm-sync",
                    experiences: [entryA, entryB],
                    countedEvents: ["ev_warm"],
                    assetBaseUrl: "https://cdn.nuxie.dev"
                )
            ),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        await initialStore.close()

        // 1. Warm reopen with same trust roots: Frame-0 initialSynchronousState immediately has
        //    verified publications + verifiedCatalog without waiting for async actor re-verify!
        let warmStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_warm",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        XCTAssertTrue(warmStore.hasWarmHydratedCache)
        XCTAssertEqual(warmStore.initialSynchronousState.published?.experiences.map(\.experience), ["exp_a", "exp_b"])
        XCTAssertEqual(warmStore.initialSynchronousState.published?.verifiedCatalog?.publications.count, 2)
        XCTAssertEqual(warmStore.initialSynchronousState.publishedTag, "tag-warm-sync")
        XCTAssertFalse(warmStore.initialSynchronousState.preserveCachedDisksUntilSync)
        await warmStore.close()

        // 2. Tamper one persisted manifest in SQLite state_json directly -> synchronous hydration
        //    must fail closed on the tampered entry, keep the valid sibling, clear validators,
        //    and set preserveCachedDisksUntilSync = true.
        try tamperPersistedStateJSON(at: dbURL, replacing: entryB.manifestBytesBase64, with: Data("tampered".utf8).base64EncodedString())
        let tamperedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_warm",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        XCTAssertEqual(tamperedStore.initialSynchronousState.published?.experiences.map(\.experience), ["exp_a"])
        XCTAssertEqual(tamperedStore.initialSynchronousState.published?.hasDroppedEntries, true)
        XCTAssertNil(tamperedStore.initialSynchronousState.publishedTag)
        XCTAssertNil(tamperedStore.initialSynchronousState.publishedETag)
        XCTAssertTrue(tamperedStore.initialSynchronousState.preserveCachedDisksUntilSync)
        await tamperedStore.close()
    }

    // MARK: - 7. Boot `haveProvider` Forces Fresh Answers on Warm Launch (No `forceFullSync` Cascade)

    func testWarmLaunchWithBootHaveProviderRequestsFreshAnswersOnFirstSync() async throws {
        let storagePath = tempDir.appendingPathComponent("warm-boot-have", isDirectory: true)
        let apiKey = "pk_test_boot_have"
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = storagePath
        config.testingOverrides.suppressBackgroundWork = false
        config.nuxExperiences = BootstrapNoopRunner()
        let setupConfig = NuxieSetupConfiguration(from: config)

        let planBytes = Data("warm-have-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_warm_have", planBytes: planBytes)

        // Seed sync.db as if a prior process had already synced revision=42 with `answersWereOpen = true`.
        let dbURL = PrimerInstall.syncDatabaseURL(storagePath: storagePath, apiKey: apiKey, endpoint: setupConfig.apiEndpoint)
        let seedStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "user_warm_have",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let installId = await seedStore.installState().installId
        _ = try await seedStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "user_warm_have",
                heard: Date(),
                revision: 42,
                records: [],
                answers: ["exp_warm_have": SyncPlanAnswer(plan: planSha, answer: "00")],
                published: SyncPublished(tag: "tag-42", experiences: [entry], assetBaseUrl: "https://cdn.nuxie.dev")
            ),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        )
        await seedStore.close()

        let api = BootstrapMockSyncApi(
            apiKey: apiKey,
            syncHandler: { request, _ in
                // Server only sends fresh `answers` when `revision == nil` (full sync).
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 42,
                    records: [],
                    answers: request.revision == nil ? ["exp_warm_have": SyncPlanAnswer(plan: planSha, answer: "00")] : nil
                )
            }
        )

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: setupConfig,
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        // Frame 0 already hydrated verified cached publication synchronously!
        XCTAssertEqual(core.initialSnapshot.published?.experiences.map(\.experience), ["exp_warm_have"])

        core.start()

        let deadline = Date().addingTimeInterval(5)
        while await core.syncCoordinator.currentState().answersSyncSequence == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let reqs = await api.syncRequests
        XCTAssertEqual(reqs.count, 1)
        XCTAssertNil(reqs[0].revision, "Synchronous boot haveProvider must trigger fresh answers on RTT #1 (revision: nil)")
        XCTAssertEqual(reqs[0].have, [])
        XCTAssertEqual(reqs[0].published, "tag-42")
        let liveState = await core.syncCoordinator.currentState()
        XCTAssertEqual(liveState.answersSyncSequence, 1)
        XCTAssertFalse(liveState.answersOmittedHave)

        // Steady-state follow-up sync (e.g. heartbeat) must NOT re-upload bootstrap inventory.
        _ = try await core.syncCoordinator.sync(open: true)
        let allReqs = await api.syncRequests
        XCTAssertEqual(allReqs.count, 2)
        XCTAssertNotNil(allReqs[0].bootstrap, "Initial launch sync must attach bootstrap inventory")
        XCTAssertNil(allReqs[1].bootstrap, "Steady-state sync must omit bootstrap inventory")

        await core.shutdown()
    }

    // MARK: - 8. Inline Blob Ingestion Satisfies In-Flight Fetches & Survives Stale Prunes

    func testInlineBlobIngestionSatisfiesInFlightFetchAndSurvivesStaleCatalogPrune() async throws {
        let dir = tempDir.appendingPathComponent("inline-race-files", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HangingCDNURLProtocol.self]
        let hangingSession = URLSession(configuration: config)
        defer { hangingSession.invalidateAndCancel() }

        let files = PrimerFiles(directory: dir, session: hangingSession)
        let planBytes = Data("inline-wins-over-slow-cdn".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let staleHash = String(repeating: "f", count: 64)

        // Start a slow/hanging CDN acquisition for `planSha`.
        let ensureTask = Task {
            try await files.ensure(
                key: "plans/exp/plan.bin",
                sha256: planSha,
                sizeBytes: planBytes.count,
                base: URL(string: "https://cdn.nuxie.dev")!
            )
        }

        // Snapshot epoch BEFORE inline ingestion (simulating a stale prune queued by an earlier catalog).
        let staleEpoch = files.currentInlineProtectionEpoch()

        // Wait briefly so `ensureTask` enters `fetching[planSha]`.
        try await Task.sleep(nanoseconds: 50_000_000)

        // Inline blob arrives from `/v1/sync`: must write atomically and wake `ensureTask` immediately.
        let writtenURL = try await files.ingestVerifiedBlob(
            sha256: planSha,
            bytes: planBytes,
            expectedSize: planBytes.count
        )
        let ensuredURL = try await ensureTask.value
        XCTAssertEqual(ensuredURL, writtenURL)
        XCTAssertEqual(files.storedVerifiedSync(sha256: planSha, expectedSize: planBytes.count), planBytes)

        // A stale prune (`inlineEpoch == staleEpoch`) that only names `staleHash` must NOT delete `planSha`.
        let kept = PrimerKeptFiles()
        kept.name([staleHash])
        await files.keep(kept, inlineEpoch: staleEpoch)
        XCTAssertEqual(
            files.storedVerifiedSync(sha256: planSha, expectedSize: planBytes.count),
            planBytes,
            "Stale catalog prune must not delete freshly ingested inline blob"
        )

        // Once a newer catalog epoch lands without naming `planSha`, normal pruning removes it.
        let currentEpoch = files.currentInlineProtectionEpoch()
        XCTAssertGreaterThan(currentEpoch, staleEpoch)
        await files.keep(kept, inlineEpoch: currentEpoch)
        XCTAssertNil(files.stored(planSha), "Unreferenced blob must be pruned once newer catalog epoch lands")

        await files.close()
    }

    // MARK: - 9. No Runner Available Skips Bootstrap & Have Provider

    func testDisabledExperiencesRunnerSkipsBootstrapInventory() async throws {
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_no_runner",
            syncHandler: { request, _ in
                SyncResponse(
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
        let config = NuxieConfiguration(apiKey: "pk_test_no_runner")
        config.environment = .development
        config.experiencesEnabled = false
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("no-runner-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = true

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        overrides.prewarmGfx = { true }

        let core = try NuxieCore(
            configuration: NuxieSetupConfiguration(from: config),
            featureInfo: FeatureInfo(),
            overrides: overrides
        )
        _ = try await core.syncCoordinator.sync(open: true)
        let reqs = await api.syncRequests
        XCTAssertEqual(reqs.count, 1)
        XCTAssertNil(reqs[0].bootstrap, "Must not attach iOS bootstrap inventory when no experience runner is active")
        await core.shutdown()
    }

    // MARK: - 10. Corrupt Cached File Advertised in `have_blobs` Evicted & Repaired from CDN

    func testCorruptCachedFileAdvertisedInHaveBlobsIsEvictedAndRepairedFromCDN() async throws {
        let dir = tempDir.appendingPathComponent("corrupt-cache-repair", isDirectory: true)
        let cdnDir = tempDir.appendingPathComponent("local-cdn", isDirectory: true)
        let shaDir = dir.appendingPathComponent("sha256", isDirectory: true)
        try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cdnDir.appendingPathComponent("plans/exp", isDirectory: true), withIntermediateDirectories: true)

        let cleanBytes = Data("clean-verified-plan-bytes-after-repair".utf8)
        let cleanSha = Self.sha256Hex(cleanBytes)
        try cleanBytes.write(to: cdnDir.appendingPathComponent("plans/exp/plan.bin"))

        // Corrupt the cached file on disk under the clean filename (simulating disk corruption
        // on restart after `have_blobs` advertised the filename without reading contents).
        let corruptBytes = Data("CORRUPT-bytes-with-same-len-or-shorter".utf8)
        try corruptBytes.write(to: shaDir.appendingPathComponent(cleanSha))

        let files = PrimerFiles(directory: dir, session: .shared)
        XCTAssertEqual(files.cachedSha256Hashes(), [cleanSha])
        XCTAssertNil(
            files.storedVerifiedSync(sha256: cleanSha, expectedSize: cleanBytes.count),
            "Synchronous verified read must fail closed on corrupt cached file"
        )

        // Fallback acquisition must verify on cache hit, evict the corrupt file, and fetch clean bytes from CDN.
        let repairedURL = try await files.ensure(
            key: "plans/exp/plan.bin",
            sha256: cleanSha,
            sizeBytes: cleanBytes.count,
            base: cdnDir
        )
        XCTAssertEqual(try Data(contentsOf: repairedURL), cleanBytes)
        XCTAssertEqual(files.storedVerifiedSync(sha256: cleanSha, expectedSize: cleanBytes.count), cleanBytes)

        // A manifest `sizeBytes` mismatch against a valid SHA-256 file must fail closed
        // WITHOUT deleting the valid content-addressed file.
        do {
            _ = try await files.ensure(
                key: "plans/exp/plan.bin",
                sha256: cleanSha,
                sizeBytes: cleanBytes.count + 7,
                base: cdnDir
            )
            XCTFail("Expected sizeMismatch when manifest sizeBytes disagrees with valid cached file")
        } catch let error as BoundedFileVerificationError {
            XCTAssertEqual(error, .sizeMismatch(expected: cleanBytes.count + 7, actual: cleanBytes.count))
        }
        XCTAssertEqual(
            files.storedVerifiedSync(sha256: cleanSha, expectedSize: cleanBytes.count),
            cleanBytes,
            "Valid content-addressed file must survive a manifest sizeBytes mismatch"
        )

        await files.close()
    }

    // MARK: - 11. Cancelled Ensure / Invalidate Never Deletes Valid Cached Files

    func testCancelledEnsureAndInvalidateNeverDeleteValidCachedFile() async throws {
        let dir = tempDir.appendingPathComponent("cancelled-cache-safety", isDirectory: true)
        let files = PrimerFiles(directory: dir, session: .shared)
        let validBytes = Data("valid-offline-asset-bytes".utf8)
        let validSha = Self.sha256Hex(validBytes)
        _ = try await files.ingestVerifiedBlob(sha256: validSha, bytes: validBytes, expectedSize: validBytes.count)

        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await files.ensure(
                    key: "assets/valid.bin",
                    sha256: validSha,
                    sizeBytes: validBytes.count,
                    base: URL(string: "https://cdn.nuxie.dev")!
                )
                XCTFail("Expected CancellationError from already-cancelled ensure task")
            } catch is CancellationError {
                // Expected
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
            await files.invalidateIfCorrupt(sha256: validSha, maximumBytes: validBytes.count)
        }
        await cancelledTask.value

        XCTAssertEqual(
            files.storedVerifiedSync(sha256: validSha, expectedSize: validBytes.count),
            validBytes,
            "Cancelling ensure or invalidateIfCorrupt must never delete a valid cached file"
        )
        await files.close()
    }

    // MARK: - 12. Inline Completion Validates Each Waiter's Requested Size

    func testInlineCompletionRejectsMismatchedWaiterSizeWhileSatisfyingMatchingWaiter() async throws {
        let dir = tempDir.appendingPathComponent("waiter-size-check", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HangingCDNURLProtocol.self]
        let hangingSession = URLSession(configuration: config)
        defer { hangingSession.invalidateAndCancel() }

        let files = PrimerFiles(directory: dir, session: hangingSession)
        let planBytes = Data("exact-size-inline-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)

        let matchingWaiter = Task {
            try await files.ensure(
                key: "plans/exp/plan.bin",
                sha256: planSha,
                sizeBytes: planBytes.count,
                base: URL(string: "https://cdn.nuxie.dev")!
            )
        }
        let mismatchedWaiter = Task {
            try await files.ensure(
                key: "plans/exp/plan.bin",
                sha256: planSha,
                sizeBytes: planBytes.count + 99,
                base: URL(string: "https://cdn.nuxie.dev")!
            )
        }

        try await Task.sleep(nanoseconds: 50_000_000)

        let writtenURL = try await files.ingestVerifiedBlob(
            sha256: planSha,
            bytes: planBytes,
            expectedSize: planBytes.count
        )
        let matchedURL = try await matchingWaiter.value
        XCTAssertEqual(matchedURL, writtenURL)

        do {
            _ = try await mismatchedWaiter.value
            XCTFail("Expected sizeMismatch for waiter requesting wrong byte count")
        } catch let error as BoundedFileVerificationError {
            XCTAssertEqual(error, .sizeMismatch(expected: planBytes.count + 99, actual: planBytes.count))
        }
        await files.close()
    }

    // MARK: - 13. Origin Timeout Triggers Off-Lane Edge Published Fallback

    func testOriginTimeoutTriggersOffLaneEdgePublishedFallback() async throws {
        let planBytes = Data("edge-timeout-fallback-plan".utf8)
        let entry = try Self.signedExperience(experienceId: "exp_timeout_fallback", planBytes: planBytes)
        let edgePublished = SyncPublished(
            tag: "tag-timeout-edge",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_timeout",
            syncHandler: { _, _ in
                throw NuxieSyncApiError.timeout
            },
            publishedHandler: { _ in
                .modified(edgePublished, etag: "\"tag-timeout-edge\"")
            }
        )

        let dbURL = tempDir.appendingPathComponent("timeout-fallback.db")
        let store = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_timeout",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(api: api, store: store)

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected .timeout error to propagate immediately without waiting on Edge")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .timeout)
        }

        let deadline = Date().addingTimeInterval(5)
        while await coordinator.currentState().published?.experiences.isEmpty ?? true, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let state = await coordinator.currentState()
        XCTAssertEqual(state.published?.experiences.map(\.experience), ["exp_timeout_fallback"])
        let edgeCount = await api.fetchPublishedCount
        XCTAssertEqual(edgeCount, 1)
        await store.close()
    }

    // MARK: - 14. Persisted Records Stay Unconfirmed Across Warm Hydration & applyFacts

    func testWarmHydratedRecordsStayUnconfirmedAcrossApplyFactsUntilLiveSync() async throws {
        let dbURL = tempDir.appendingPathComponent("records-confirm.db")
        let initialStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_rec",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let installId = await initialStore.installState().installId
        let persistedRecord = SyncRecord(experience: "exp_rec", id: 7, generation: 1, alive: true, copy: "deadbeef")
        let afterLive = try await initialStore.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_rec",
                heard: Date(),
                revision: 1,
                records: [persistedRecord],
                answers: [:]
            ),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        ).snapshot
        XCTAssertEqual(afterLive.recordsSyncSequence.value, 1)
        await initialStore.close()

        // Reopen DB on warm restart: persisted record exists on disk, but `recordsSyncSequence` MUST be 0.
        let warmStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_rec",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        XCTAssertEqual(warmStore.initialSynchronousState.records, [persistedRecord])
        XCTAssertEqual(warmStore.initialSynchronousState.recordsSyncSequence.value, 0)

        // Non-sync `applyFacts` (e.g. purchase/spend) must NOT confirm persisted records.
        let afterFacts = try await warmStore.applyFacts(
            SyncFacts(revision: 2),
            serverNow: Date(),
            installId: installId
        ).snapshot
        XCTAssertEqual(afterFacts.recordsSyncSequence.value, 0, "applyFacts must not mark persisted disk records as live-confirmed")
        await warmStore.close()
    }

    // MARK: - 15. Counted-Event Reconciliation Barrier Flags Intermediate Snapshot

    func testCountedEventReconciliationMarksIntermediateSnapshotPendingUntilFollowUpSync() async throws {
        let planBytes = Data("counted-reconcile-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_reconcile", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-reconcile",
            experiences: [entry],
            countedEvents: ["purchase_tapped"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let secondSyncEntered = BootstrapGate()
        let releaseSecondSync = BootstrapGate()
        let callCounter = BootstrapLockedBox<Int>(0)

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_reconcile",
            syncHandler: { request, _ in
                let call = callCounter.mutate { val -> Int in
                    val += 1
                    return val
                }
                if call == 1 {
                    return SyncResponse(
                        taken: 0,
                        now: Date(),
                        id: request.person.id,
                        heard: Date(),
                        revision: 1,
                        records: [],
                        answers: ["exp_reconcile": SyncPlanAnswer(plan: planSha, answer: "00")],
                        published: published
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
                    answers: ["exp_reconcile": SyncPlanAnswer(plan: planSha, answer: "00")]
                )
            }
        )

        let dbURL = tempDir.appendingPathComponent("reconcile-barrier.db")
        let store = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_reconcile",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            haveProvider: { [] }
        )

        // Enqueue an unclassified edge event BEFORE `published` arrives.
        _ = try await coordinator.trackEvent(name: "purchase_tapped")

        let syncTask = Task {
            try await coordinator.sync(open: true)
        }

        // Wait until the follow-up sync carrying the newly promoted counted event is in flight.
        await secondSyncEntered.wait()

        // While the follow-up sync is held, the intermediate snapshot must flag `hasPendingReconciledSync == true`.
        let intermediate = await coordinator.currentState()
        XCTAssertTrue(
            intermediate.hasPendingReconciledSync.value,
            "Intermediate bootstrap snapshot must be flagged pending while promoted counted events sync"
        )

        // Release the follow-up sync and confirm the final reconciled snapshot clears the pending flag.
        await releaseSecondSync.open()
        let finalSnap = try await syncTask.value
        XCTAssertFalse(finalSnap.hasPendingReconciledSync.value)
        XCTAssertEqual(finalSnap.revision, 2)
        await store.close()
    }

    #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
    // MARK: - 16. Real PrimerHost + PrimerDevice Cold Bootstrap Inline Plan (Zero CDN Fetches)

    @MainActor
    func testRealPrimerHostColdBootstrapOpensInlinePlanWithZeroCDNFetchesAndReusesAnswer() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let fixturePlanURL = repoRoot
            .appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin")
        let planBytes = try Data(contentsOf: fixturePlanURL)
        let planSha = Self.sha256Hex(planBytes)
        let answerCurrentHex = "50524d4304050001000001070000000000000000000000"

        let entry = try Self.signedExperience(
            experienceId: "exp_real_host_inline",
            planBytes: planBytes
        )
        let published = SyncPublished(
            tag: "tag-real-host-1",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let inlineBlobs = [planSha: try Self.makeInlineGzipBlob(for: planBytes)]

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_real_host",
            syncHandler: { request, _ in
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [
                        "exp_real_host_inline": SyncPlanAnswer(plan: planSha, answer: answerCurrentHex),
                    ],
                    published: request.published == "tag-real-host-1" ? nil : published,
                    assetBaseUrl: "https://cdn.nuxie.dev",
                    blobs: request.bootstrap?.haveBlobs.contains(planSha) == true ? nil : inlineBlobs
                )
            }
        )

        // Configure a URLSession that FAILS the test if any CDN request is ever made for plan.bin!
        let cdnHits = BootstrapLockedBox<Int>(0)
        CountingFailingCDNURLProtocol.onRequest = { _ in
            cdnHits.mutate { $0 += 1 }
        }
        defer { CountingFailingCDNURLProtocol.onRequest = nil }
        let cdnSessionConfig = URLSessionConfiguration.ephemeral
        cdnSessionConfig.protocolClasses = [CountingFailingCDNURLProtocol.self]
        let cdnSession = URLSession(configuration: cdnSessionConfig)
        defer { cdnSession.invalidateAndCancel() }

        let presenting = UIViewController()
        let host = PrimerHost(presentingFrom: { presenting }, askWait: 5.0)
        let config = NuxieConfiguration(apiKey: "pk_test_real_host")
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("real-host-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = false
        config.testingOverrides.urlSession = cdnSession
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

        // Wait for the bootstrap sync to land, inline plan.bin to be ingested, and PrimerDevice to settle.
        let deadline = Date().addingTimeInterval(5)
        while await core.syncCoordinator.currentState().answersSyncSequence == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Offer the start event (`opened`) and wait until PrimerHost starts the record from the inline plan.
        let startDeadline = Date().addingTimeInterval(5)
        while host.recordsStarted == 0, Date() < startDeadline {
            await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(1), values: [:], person: 1))
            if host.recordsStarted > 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(host.recordsStarted, 1, "Real PrimerHost must open and start the experience from the inline plan")
        XCTAssertEqual(cdnHits.get(), 0, "Inline plan.bin must open synchronously with zero CDN downloads")
        let edgeCount = await api.fetchPublishedCount
        XCTAssertEqual(edgeCount, 0, "Healthy cold bootstrap must not hit GET /v1/published")
        // Verify no empty-item `ask` / `forceFullSync` retry was sent after the single bootstrap sync
        // (any follow-up sync after bootstrap must only carry real Nux reports like `.word`/`.start`).
        let reqs = await api.syncRequests
        XCTAssertGreaterThanOrEqual(reqs.count, 1)
        let emptyItemReqs = reqs.filter { $0.items.isEmpty }
        XCTAssertEqual(
            emptyItemReqs.count,
            1,
            "Real PrimerDevice.launch() must reuse the bootstrap answer instead of issuing a second empty ask/forceFullSync round trip"
        )

        await core.shutdown()
    }

    @MainActor
    func testRealPrimerHostPreviewShowKeepsCurrentSheetWhileNewDraftDownloadsThenSwapsCleanly() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Primer
            .deletingLastPathComponent() // NuxieUnitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let v1Bytes = try Data(
            contentsOf: repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/two-starts-first/plan.bin")
        )
        let v2Bytes = try Data(
            contentsOf: repoRoot.appendingPathComponent("Tests/NuxMachineTests/Fixtures/bytes/tracks-on-close/plan.bin")
        )
        let v1Sha = Self.sha256Hex(v1Bytes)
        let v2Sha = Self.sha256Hex(v2Bytes)
        let expId = "exp_live_swap"
        let answerCurrentHex = "50524d4304050001000001070000000000000000000000"

        let v1Entry = try Self.signedExperience(experienceId: expId, versionId: "ver_1", planBytes: v1Bytes)
        let v2Entry = try Self.signedExperience(experienceId: expId, versionId: "ver_2", planBytes: v2Bytes)
        let v1Published = SyncPublished(
            tag: "draft-v1",
            experiences: [v1Entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let v2Published = SyncPublished(
            tag: "draft-v2",
            experiences: [v2Entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let v1Blobs = [v1Sha: try Self.makeInlineGzipBlob(for: v1Bytes)]

        let serveV2 = BootstrapLockedBox<Bool>(false)
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_preview_swap",
            syncHandler: { request, _ in
                let useV2 = serveV2.get()
                if useV2 {
                    return SyncResponse(
                        taken: request.items.last?.n ?? 0,
                        now: Date(),
                        id: request.person.id,
                        heard: Date(),
                        revision: 2,
                        records: [],
                        answers: [expId: SyncPlanAnswer(plan: v2Sha, answer: answerCurrentHex)],
                        published: request.published == "draft-v2" ? nil : v2Published,
                        assetBaseUrl: "https://cdn.nuxie.dev",
                        blobs: nil // force CDN fetch for v2 so we can gate download timing
                    )
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [expId: SyncPlanAnswer(plan: v1Sha, answer: answerCurrentHex)],
                    published: request.published == "draft-v1" ? nil : v1Published,
                    assetBaseUrl: "https://cdn.nuxie.dev",
                    blobs: request.bootstrap?.haveBlobs.contains(v1Sha) == true ? nil : v1Blobs
                )
            }
        )

        let v2DownloadRequested = expectation(description: "v2 plan download requested")
        let allowV2Download = DispatchSemaphore(value: 0)
        GatedPreviewPlanURLProtocol.handler = { request in
            v2DownloadRequested.fulfill()
            _ = allowV2Download.wait(timeout: .now() + 5)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            return (response, v2Bytes)
        }
        defer {
            allowV2Download.signal()
            GatedPreviewPlanURLProtocol.handler = nil
        }

        let cdnSessionConfig = URLSessionConfiguration.ephemeral
        cdnSessionConfig.protocolClasses = [GatedPreviewPlanURLProtocol.self]
        let cdnSession = URLSession(configuration: cdnSessionConfig)
        defer { cdnSession.invalidateAndCancel() }

        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let hostContainer = ImmediateHostContainer(window: window)
        window.isHidden = false
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let host = PrimerHost(presentingFrom: { hostContainer.current }, askWait: 0.2)
        let config = NuxieConfiguration(apiKey: "pk_test_preview_swap")
        config.environment = .development
        config.experiencesEnabled = true
        config.testingOverrides.customStoragePath = tempDir.appendingPathComponent("preview-swap-core", isDirectory: true)
        config.testingOverrides.suppressBackgroundWork = true
        config.testingOverrides.urlSession = cdnSession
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
        defer {
            hostContainer.releasePendingDismiss()
            Task { await core.shutdown() }
        }

        // 1. Sync v1 inline and present v1 (`.pageSheet`) on screen.
        _ = try await core.syncCoordinator.sync(open: true)
        await host.presentPreviewExperience(expId)
        let v1Deadline = Date().addingTimeInterval(5)
        while Date() < v1Deadline {
            if hostContainer.presentedViewController?.modalPresentationStyle == .pageSheet {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(
            hostContainer.presentedViewController?.modalPresentationStyle,
            .pageSheet,
            "v1 pageSheet must be presented before pushing v2"
        )
        let v1PresentedVC = try XCTUnwrap(hostContainer.presentedViewController)

        // 2. Sync v2 catalog (without inline blobs so CDN fetch is gated), then immediately push Show!
        //    `presentPreviewExperience` reconciles `deviceSync.currentState()`, starts v2's download,
        //    and MUST keep v1 visible while v2 is still downloading.
        serveV2.set(true)
        _ = try await core.syncCoordinator.sync(open: true)
        await host.presentPreviewExperience(expId)
        await fulfillment(of: [v2DownloadRequested], timeout: 5.0)
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertTrue(
            hostContainer.presentedViewController === v1PresentedVC,
            "v1 sheet must remain on screen while v2 .nux plan is still downloading"
        )
        XCTAssertEqual(host.recordsStarted, 1)

        // 3. Hold v1's UIKit dismiss completion on a gate, then release v2 download:
        //    v1 dismissal must begin once v2 opens, and v2 must NOT attempt to present while
        //    v1's modal dismissal is still in flight (otherwise UIKit rejects with `edge.no-host`).
        let v1DismissBegan = expectation(description: "v1 UIKit dismiss began after v2 opened")
        hostContainer.holdNextDismiss {
            v1DismissBegan.fulfill()
        }
        allowV2Download.signal()
        await fulfillment(of: [v1DismissBegan], timeout: 5.0)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            host.recordsStarted,
            1,
            "v2 must not start presenting until v1's modal dismissal finishes"
        )
        XCTAssertEqual(hostContainer.presentWhileAlreadyPresentingCount, 0)

        // Finish v1 dismissal -> v2 presents cleanly!
        hostContainer.releasePendingDismiss()
        let v2Deadline = Date().addingTimeInterval(5)
        while Date() < v2Deadline {
            if let vc = hostContainer.presentedViewController,
               vc !== v1PresentedVC,
               vc.modalPresentationStyle == .pageSheet {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(
            hostContainer.presentedViewController != nil && hostContainer.presentedViewController !== v1PresentedVC,
            "v2 sheet must present cleanly after v1 finishes teardown"
        )
        XCTAssertEqual(host.recordsStarted, 2)
        XCTAssertEqual(hostContainer.presentWhileAlreadyPresentingCount, 0)
        let firstV2VC = try XCTUnwrap(hostContainer.presentedViewController)

        // 4. Pushing Show again for the already-open v2 cleanly tears down and re-presents a fresh sheet.
        await host.presentPreviewExperience(expId)
        let reopenDeadline = Date().addingTimeInterval(5)
        while Date() < reopenDeadline {
            if let vc = hostContainer.presentedViewController,
               vc !== firstV2VC,
               vc.modalPresentationStyle == .pageSheet {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(
            hostContainer.presentedViewController != nil && hostContainer.presentedViewController !== firstV2VC,
            "Repeated preview Show must re-present a fresh sheet instead of dropping back to the host app"
        )
        XCTAssertEqual(host.recordsStarted, 3)
        XCTAssertEqual(hostContainer.presentWhileAlreadyPresentingCount, 0)

        await host.dismiss()
        await core.shutdown()
    }
    #endif

    // MARK: - 17. Counted Event During Inline Ingestion Keeps Barrier & Survives Non-Sync Publish

    func testCountedEventDuringInlineIngestionKeepsPendingBarrierAcrossFailureAndNonSyncPublish() async throws {
        let planBytes = Data("inline-ingestion-reconcile-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_inline_reconcile", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-inline-reconcile",
            experiences: [entry],
            countedEvents: ["late_counted"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let blobs = [planSha: try Self.makeInlineGzipBlob(for: planBytes)]

        let syncCalls = BootstrapLockedBox<Int>(0)
        let failSecondSync = BootstrapLockedBox<Bool>(true)
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_inline_reconcile",
            syncHandler: { request, _ in
                let call = syncCalls.mutate { v -> Int in
                    v += 1
                    return v
                }
                if call == 1 {
                    return SyncResponse(
                        taken: 0,
                        now: Date(),
                        id: request.person.id,
                        heard: Date(),
                        revision: 1,
                        records: [],
                        answers: ["exp_inline_reconcile": SyncPlanAnswer(plan: planSha, answer: "00")],
                        published: published,
                        blobs: blobs
                    )
                }
                if call == 2 && failSecondSync.get() {
                    throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "503")
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 2,
                    records: [],
                    answers: ["exp_inline_reconcile": SyncPlanAnswer(plan: planSha, answer: "00")]
                )
            }
        )

        let dbURL = tempDir.appendingPathComponent("inline-reconcile.db")
        let store = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_inline_reconcile",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinatorBox = BootstrapLockedBox<SyncCoordinator?>(nil)
        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            haveProvider: { [] },
            inlineBlobHandler: { _, _ in
                if let coord = coordinatorBox.get() {
                    _ = try? await coord.trackEvent(name: "late_counted")
                }
            }
        )
        coordinatorBox.set(coordinator)

        // First sync runs with empty outbox; during inline blob ingestion a counted event arrives,
        // forcing an immediate follow-up sync which fails on call #2.
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected second follow-up sync to fail with 503")
        } catch let err as NuxieSyncApiError {
            if case .serviceUnavailable = err {
                // expected
            } else {
                XCTFail("Unexpected API error: \(err)")
            }
        }

        XCTAssertEqual(syncCalls.get(), 2, "Counted event arriving during inline ingestion must trigger follow-up sync")
        let afterFail = await coordinator.currentState()
        XCTAssertTrue(afterFail.hasPendingReconciledSync.value, "Failed follow-up sync must keep reconciliation barrier active")
        XCTAssertFalse(afterFail.answersReusableInCurrentForeground.value)

        // A subsequent non-sync publish (e.g. fetchPublished) must NOT clear the pending barrier.
        let afterPublish = try await coordinator.fetchPublished(onlyIfEmpty: false)
        XCTAssertNotNil(afterPublish)
        let afterNonSync = await coordinator.currentState()
        XCTAssertTrue(afterNonSync.hasPendingReconciledSync.value, "Non-sync publish must preserve reconciliation barrier")
        XCTAssertFalse(afterNonSync.answersReusableInCurrentForeground.value)

        // Once the follow-up sync actually drains the counted event, the barrier clears.
        failSecondSync.set(false)
        let reconciled = try await coordinator.sync(open: true)
        XCTAssertFalse(reconciled.hasPendingReconciledSync.value)
        XCTAssertTrue(reconciled.answersReusableInCurrentForeground.value)
        await store.close()
    }

    // MARK: - 18. Foreground Transition Invalidates Bootstrap Answer Reuse

    func testForegroundTransitionInvalidatesBootstrapAnswerReuse() async throws {
        let planBytes = Data("fg-gen-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_fg", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-fg",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_fg",
            syncHandler: { request, _ in
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: ["exp_fg": SyncPlanAnswer(plan: planSha, answer: "00")],
                    published: published
                )
            }
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("fg-gen.db"),
            initialDistinctId: "anon_fg",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(api: api, store: store, haveProvider: { [] })

        let synced = try await coordinator.sync(open: true)
        XCTAssertTrue(synced.answersReusableInCurrentForeground.value)

        // Backgrounding advances foregroundGeneration and immediately invalidates reuse.
        await coordinator.stopForeground()
        let afterBg = await coordinator.currentState()
        XCTAssertFalse(afterBg.answersReusableInCurrentForeground.value)

        await coordinator.shutdown()
        await store.close()
    }

    // MARK: - 19. Bootstrap 413 on Synthetic Empty Classification Sync Retries Empty Sync

    func testBootstrap413OnEmptyClassificationRetriesEmptySyncWithoutBootstrap() async throws {
        let planBytes = Data("413-empty-plan".utf8)
        let entry = try Self.signedExperience(experienceId: "exp_413", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-413",
            experiences: [entry],
            countedEvents: ["evt_413"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let callCount = BootstrapLockedBox<Int>(0)
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_413",
            syncHandler: { request, _ in
                let call = callCount.mutate { v -> Int in
                    v += 1
                    return v
                }
                if call == 1 {
                    throw NuxieSyncApiError.payloadTooLarge(message: "413")
                }
                return SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: Int64(call),
                    records: [],
                    answers: [:],
                    published: call == 2 ? published : nil
                )
            }
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("413-empty.db"),
            initialDistinctId: "anon_413",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(
            api: api,
            store: store,
            haveProvider: { [] },
            bootstrapProvider: {
                SyncBootstrapRequest(haveBlobs: [String(repeating: "a", count: 64)])
            }
        )

        // Queue an unclassified event while `published == nil`.
        _ = try await coordinator.trackEvent(name: "evt_413")
        _ = try await coordinator.sync(open: true)

        let reqs = await api.syncRequests
        XCTAssertEqual(reqs.count, 3)
        // Call 1: synthetic empty sync WITH bootstrap -> 413
        XCTAssertTrue(reqs[0].items.isEmpty)
        XCTAssertNotNil(reqs[0].bootstrap)
        // Call 2: retried synthetic empty sync WITHOUT bootstrap (before sending evt_413!)
        XCTAssertTrue(reqs[1].items.isEmpty, "413 on synthetic empty classification sync must retry empty sync before batching")
        XCTAssertNil(reqs[1].bootstrap)
        // Call 3: follow-up sync carrying the promoted counted event
        XCTAssertEqual(reqs[2].items.count, 1)
        await store.close()
    }

    // MARK: - 20. Transport Error Triggers Degraded Edge Fallback & Shutdown Drains It

    func testTransportErrorTriggersEdgeFallbackAndShutdownDrainsInFlightFallback() async throws {
        let planBytes = Data("transport-fallback-plan".utf8)
        let entry = try Self.signedExperience(experienceId: "exp_transport", planBytes: planBytes)
        let edgePublished = SyncPublished(
            tag: "tag-edge-transport",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )

        let edgeEntered = BootstrapGate()
        let releaseEdge = BootstrapGate()
        let edgeFinished = BootstrapLockedBox<Bool>(false)

        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_transport",
            syncHandler: { _, _ in
                throw NuxieSyncApiError.transportError("origin unreachable")
            },
            publishedHandler: { _ in
                await edgeEntered.open()
                await releaseEdge.wait()
                edgeFinished.set(true)
                return .modified(edgePublished, etag: "\"etag-transport\"")
            }
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("transport-fallback.db"),
            initialDistinctId: "anon_transport",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(api: api, store: store, haveProvider: { [] })

        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("Expected transportError")
        } catch let error as NuxieSyncApiError {
            if case .transportError = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // Wait for the off-lane Edge fallback triggered by `.transportError` to start.
        await edgeEntered.wait()
        await releaseEdge.open()

        let deadline = Date().addingTimeInterval(3)
        while await coordinator.currentState().published?.tag != "tag-edge-transport", Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(edgeFinished.get())
        let state = await coordinator.currentState()
        XCTAssertEqual(state.published?.tag, "tag-edge-transport")

        await coordinator.shutdown()
        await store.close()
    }

    // MARK: - 21. Large File Preserved Above Inspection Ceiling & Close Drains Cancelled Fetch

    func testInvalidateIfCorruptPreservesFileAboveInspectionCeilingAndCloseDrainsCancelledFetch() async throws {
        let filesDir = tempDir.appendingPathComponent("files-drain", isDirectory: true)
        let validBytes = Data(repeating: 0x42, count: 2_048)
        let validSha = Self.sha256Hex(validBytes)
        let shaDir = filesDir.appendingPathComponent("sha256", isDirectory: true)
        try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: true)
        let storedFile = shaDir.appendingPathComponent(validSha)
        try validBytes.write(to: storedFile)

        let files = PrimerFiles(directory: filesDir, session: .shared)
        // Inspecting with a ceiling smaller than the file's valid size must NOT evict it.
        await files.invalidateIfCorrupt(sha256: validSha, maximumBytes: 512)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: storedFile.path),
            "invalidateIfCorrupt must preserve valid files exceeding the inspection ceiling"
        )

        // Protecting an existing valid cache hit must advance inline protection epoch.
        let epochBefore = files.currentInlineProtectionEpoch()
        let protected = await files.protectVerifiedStoredFile(sha256: validSha, expectedSize: validBytes.count)
        XCTAssertTrue(protected)
        XCTAssertGreaterThan(files.currentInlineProtectionEpoch(), epochBefore)

        // Start a file fetch, cancel the waiter, and ensure `close()` drains cleanly.
        let fetchBytes = Data(repeating: 0x77, count: 1_024)
        let fetchSha = Self.sha256Hex(fetchBytes)
        let sourceURL = tempDir.appendingPathComponent("source.bin")
        try fetchBytes.write(to: sourceURL)
        let fetchTask = Task {
            try await files.ensure(
                key: "source.bin",
                sha256: fetchSha,
                sizeBytes: fetchBytes.count,
                base: tempDir
            )
        }
        fetchTask.cancel()
        _ = try? await fetchTask.value
        await files.close()
    }

    // MARK: - 22. Region Redirect (421) Bumps recordsSyncSequence to Invalidate Stale Copies

    func testRegionRedirectSetHomeBumpsRecordsSyncSequenceToInvalidateQueuedCopies() async throws {
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("region-redirect.db"),
            initialDistinctId: "anon_region",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let installId = await store.installState().installId
        let liveRecord = SyncRecord(experience: "exp_region", id: 9, generation: 2, alive: true, copy: "aabb")
        let afterLive = try await store.applySyncResponseAndAcknowledge(
            SyncResponse(
                taken: 0,
                now: Date(),
                id: "anon_region",
                heard: Date(),
                revision: 1,
                records: [liveRecord],
                answers: [:]
            ),
            installId: installId,
            sentHave: [],
            omittedHave: false,
            sentPublishedTag: nil,
            wasOpen: true
        ).snapshot
        XCTAssertEqual(afterLive.recordsSyncSequence.value, 1)
        XCTAssertEqual(afterLive.records.count, 1)

        let moved = try await store.setHome(URL(string: "https://eu.sdk.nuxie.dev")!, installId: installId)
        XCTAssertTrue(moved.didChange)
        XCTAssertTrue(moved.snapshot.records.isEmpty)
        XCTAssertEqual(moved.snapshot.answersSyncSequence, 0)
        XCTAssertGreaterThan(
            moved.snapshot.recordsSyncSequence.value,
            afterLive.recordsSyncSequence.value,
            "421 region move must advance recordsSyncSequence so PrimerHost/PrimerDevice clear stale server records"
        )
        await store.close()
    }

    // MARK: - 23. Edge Catalog Admission Promoting Counted Event Sets Pending Barrier

    func testEdgeCatalogAdmissionPromotingCountedEventFlagsPendingBarrier() async throws {
        let planBytes = Data("edge-promote-plan".utf8)
        let entry = try Self.signedExperience(experienceId: "exp_edge_promote", planBytes: planBytes)
        let edgePublished = SyncPublished(
            tag: "tag-edge-promote",
            experiences: [entry],
            countedEvents: ["edge_promoted_evt"],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_edge_promote",
            syncHandler: { request, _ in
                SyncResponse(
                    taken: request.items.last?.n ?? 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: [],
                    answers: [:]
                )
            },
            publishedHandler: { _ in
                .modified(edgePublished, etag: "\"etag-edge-promote\"")
            }
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("edge-promote.db"),
            initialDistinctId: "anon_edge_promote",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(api: api, store: store, haveProvider: { [] })

        // Capture event while `published == nil` (unclassified edge event).
        _ = try await coordinator.trackEvent(name: "edge_promoted_evt")

        // Edge catalog admission promotes `edge_promoted_evt` inside `applyPublishedIfEmpty`.
        _ = try await coordinator.fetchPublished(onlyIfEmpty: true)
        let afterEdge = await coordinator.currentState()
        XCTAssertTrue(
            afterEdge.hasPendingReconciledSync.value,
            "Edge catalog admission that promotes a counted event must flag pending reconciliation"
        )
        XCTAssertFalse(afterEdge.answersReusableInCurrentForeground.value)
        await store.close()
    }

    // MARK: - 24. Returning to Foreground Requests Fresh Answers and Rejects still_open Renewal

    func testStillOpenAfterBackgroundDoesNotRenewForegroundAnswerFreshness() async throws {
        let planBytes = Data("still-open-fg-plan".utf8)
        let planSha = Self.sha256Hex(planBytes)
        let entry = try Self.signedExperience(experienceId: "exp_still_open_fg", planBytes: planBytes)
        let published = SyncPublished(
            tag: "tag-still-open-fg",
            experiences: [entry],
            countedEvents: [],
            assetBaseUrl: "https://cdn.nuxie.dev"
        )
        let callCounter = BootstrapLockedBox<Int>(0)
        let api = BootstrapMockSyncApi(
            apiKey: "pk_test_still_open_fg",
            syncHandler: { request, _ in
                let call = callCounter.mutate { v -> Int in
                    v += 1
                    return v
                }
                if call == 1 {
                    return SyncResponse(
                        taken: 0,
                        now: Date(),
                        id: request.person.id,
                        heard: Date(),
                        revision: 1,
                        records: [],
                        answers: ["exp_still_open_fg": SyncPlanAnswer(plan: planSha, answer: "00")],
                        published: published
                    )
                }
                // Simulate a server `still_open` response that omits `answers`.
                return SyncResponse(
                    taken: 0,
                    now: Date(),
                    id: request.person.id,
                    heard: Date(),
                    revision: 1,
                    records: nil,
                    answers: nil
                )
            }
        )
        let store = try SyncStore(
            databaseURL: tempDir.appendingPathComponent("still-open-fg.db"),
            initialDistinctId: "anon_still_open_fg",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let coordinator = SyncCoordinator(api: api, store: store, haveProvider: { [] })

        let first = try await coordinator.sync(open: true)
        XCTAssertEqual(first.answersSyncSequence, 1)
        XCTAssertTrue(first.answersReusableInCurrentForeground.value)

        // Background advances foregroundGeneration.
        await coordinator.stopForeground()

        // Subsequent open sync must omit `revision` to request fresh answers and, if
        // the server omits `answers` (`still_open`), must NOT renew reuse freshness.
        let second = try await coordinator.sync(open: true)
        let reqs = await api.syncRequests
        XCTAssertEqual(reqs.count, 2)
        XCTAssertNil(reqs[1].revision, "Open sync after foreground transition must request fresh answers (revision: nil)")
        XCTAssertEqual(second.answersSyncSequence, 1)
        XCTAssertFalse(
            second.answersReusableInCurrentForeground.value,
            "still_open omitting answers must not mark previous foreground answers reusable"
        )
        await store.close()
    }

    // MARK: - 25. Cumulative Manifest-Byte Budget Defers Oversized Catalog Tail

    func testWarmHydrationBoundsSynchronousVerificationByCumulativeManifestBytes() async throws {
        // Build two signed publications whose combined manifestBytesBase64 exceeds 256 KiB.
        let planBytes = Data("big-manifest-plan".utf8)
        let dummyAssetBytes = Data("asset".utf8)
        let manyAssets: [(path: String, kind: String, key: String, contentType: String, bytes: Data)] = (0..<700).map { idx in
            (
                path: "assets/image_\(idx)_\(String(repeating: "x", count: 80)).png",
                kind: "image",
                key: "objects/image_\(idx)_\(String(repeating: "y", count: 80)).png",
                contentType: "image/png",
                bytes: dummyAssetBytes
            )
        }
        let entryA = try Self.signedExperience(
            experienceId: "exp_big_a",
            planBytes: planBytes,
            assets: manyAssets
        )
        let entryB = try Self.signedExperience(
            experienceId: "exp_big_b",
            planBytes: planBytes,
            assets: manyAssets
        )
        XCTAssertGreaterThan(
            entryA.manifestBytesBase64.utf8.count + entryB.manifestBytesBase64.utf8.count,
            256 * 1_024
        )

        let dbURL = tempDir.appendingPathComponent("big-manifest-budget.db")
        let initialStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_big_manifest",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        let installId = await initialStore.installState().installId
        _ = try await initialStore.applyPublished(
            SyncPublished(tag: "tag-big", experiences: [entryA, entryB]),
            etag: "\"etag-big\"",
            installId: installId
        )
        await initialStore.close()

        let warmStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: "anon_big_manifest",
            publicationTrustRoots: Self.testDevTrustRoots,
            defaultPublicationEnvironment: "test"
        )
        XCTAssertEqual(warmStore.initialSynchronousState.published?.isProvisional, true)
        XCTAssertTrue(warmStore.initialSynchronousState.preserveCachedDisksUntilSync)
        XCTAssertLessThan(
            warmStore.initialSynchronousState.published?.experiences.count ?? 99,
            2,
            "Synchronous hydration must stop once cumulative manifest bytes exceed budget"
        )

        // Full async hydration verifies both entries completely off the synchronous init path.
        let fullSnap = await warmStore.snapshot()
        XCTAssertEqual(fullSnap.published?.experiences.count, 2)
        XCTAssertEqual(fullSnap.published?.isProvisional, false)
        await warmStore.close()
    }

    // MARK: - SQLite Tamper Helper

    private func tamperPersistedStateJSON(at dbURL: URL, replacing target: String, with replacement: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        var selectStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT state_json FROM install_meta WHERE id = 1;", -1, &selectStmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(selectStmt) }
        XCTAssertEqual(sqlite3_step(selectStmt), SQLITE_ROW)
        let count = Int(sqlite3_column_bytes(selectStmt, 0))
        let ptr = try XCTUnwrap(sqlite3_column_blob(selectStmt, 0))
        let rawText = try XCTUnwrap(String(data: Data(bytes: ptr, count: count), encoding: .utf8))
        XCTAssertTrue(rawText.contains(target))
        let mutated = Data(rawText.replacingOccurrences(of: target, with: replacement).utf8)

        var updateStmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "UPDATE install_meta SET state_json = ? WHERE id = 1;", -1, &updateStmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(updateStmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        mutated.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(updateStmt, 1, raw.baseAddress, Int32(raw.count), transient)
        }
        XCTAssertEqual(sqlite3_step(updateStmt), SQLITE_DONE)
    }
}

// MARK: - Test Doubles

private final class BootstrapLockedBox<Value>: @unchecked Sendable {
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

    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

private actor BootstrapGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private final class BootstrapNoopRunner: PrimerExperienceRunner, @unchecked Sendable {
    func begin(_ services: PrimerExperienceServices) async {}
    @MainActor func personIs(_ person: UInt64) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    @MainActor func presence(here: Bool) {}
    func offer(_ event: PrimerEvent) async {}
    func end() async {}
}

private actor BootstrapMockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL = URL(string: "https://sdk.nuxie.dev")!

    private let syncHandler: @Sendable (SyncRequest, URL?) async throws -> SyncResponse
    private let publishedHandler: (@Sendable (String?) async throws -> SyncPublishedFetchResult)?

    private(set) var syncRequests: [SyncRequest] = []
    private(set) var fetchPublishedCount: Int = 0

    init(
        apiKey: String,
        syncHandler: @escaping @Sendable (SyncRequest, URL?) async throws -> SyncResponse,
        publishedHandler: (@Sendable (String?) async throws -> SyncPublishedFetchResult)? = nil
    ) {
        self.apiKey = apiKey
        self.syncHandler = syncHandler
        self.publishedHandler = publishedHandler
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        syncRequests.append(request)
        return try await syncHandler(request, baseURL)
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
        // Hold long-poll open cleanly until cancelled so wait loop does not spin during tests.
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        fetchPublishedCount += 1
        if let publishedHandler {
            return try await publishedHandler(ifNoneMatch)
        }
        return .modified(SyncPublished(tag: "tag-default", experiences: []), etag: "\"tag-default\"")
    }
}

private final class HangingCDNURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private final class CountingFailingCDNURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var _onRequest: (@Sendable (URLRequest) -> Void)?

    static var onRequest: (@Sendable (URLRequest) -> Void)? {
        get { lock.withLock { _onRequest } }
        set { lock.withLock { _onRequest = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.onRequest?(request)
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}

private final class GatedPreviewPlanURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private static var _handler: Handler?
    private static let queue = DispatchQueue(label: "io.nuxie.tests.gated-preview-plan", attributes: .concurrent)

    static var handler: Handler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler = Self.handler
        let req = request
        Self.queue.async { [weak self] in
            guard let self else { return }
            guard let currentHandler else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let (response, data) = currentHandler(req)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
/// Hostless logic tests lack a `UIWindowScene` transition coordinator, so UIKit never completes
/// animated modal transitions or clears `presentedViewController` on `dismiss`. Rotating the
/// window's root controller upon dismiss completion lets unit tests exercise the full real
/// `PrimerHost` + `NuxMachineSheetPresenter` lifecycle while optionally gating dismiss teardown.
@MainActor
private final class ImmediateHostContainer {
    private let window: UIWindow
    private(set) var current: ImmediatePresentationViewController
    private(set) var presentWhileAlreadyPresentingCount = 0
    private var shouldHoldNextDismiss = false
    private var onHeldDismissBegan: (() -> Void)?
    private var pendingDismissAction: (() -> Void)?

    init(window: UIWindow) {
        self.window = window
        let initial = ImmediatePresentationViewController()
        self.current = initial
        install(initial)
    }

    var presentedViewController: UIViewController? {
        current.presentedViewController
    }

    func holdNextDismiss(onBegan: @escaping () -> Void) {
        shouldHoldNextDismiss = true
        onHeldDismissBegan = onBegan
    }

    func releasePendingDismiss() {
        shouldHoldNextDismiss = false
        onHeldDismissBegan = nil
        let action = pendingDismissAction
        pendingDismissAction = nil
        action?()
    }

    fileprivate func recordOverlap() {
        presentWhileAlreadyPresentingCount += 1
    }

    fileprivate func handleDismiss(
        from controller: ImmediatePresentationViewController,
        completion: (() -> Void)?
    ) {
        let completeDismiss: () -> Void = { [weak self, weak controller] in
            if let self, let controller, self.current === controller {
                let replacement = ImmediatePresentationViewController()
                self.current = replacement
                self.install(replacement)
            }
            completion?()
        }
        if shouldHoldNextDismiss {
            shouldHoldNextDismiss = false
            let began = onHeldDismissBegan
            onHeldDismissBegan = nil
            pendingDismissAction = completeDismiss
            began?()
            return
        }
        DispatchQueue.main.async { completeDismiss() }
    }

    private func install(_ controller: ImmediatePresentationViewController) {
        controller.owner = self
        window.rootViewController = controller
        controller.loadViewIfNeeded()
    }
}

private final class ImmediatePresentationViewController: UIViewController {
    weak var owner: ImmediateHostContainer?

    override func present(
        _ viewControllerToPresent: UIViewController,
        animated flag: Bool,
        completion: (() -> Void)? = nil
    ) {
        if presentedViewController != nil {
            owner?.recordOverlap()
        }
        var completed = false
        let finishOnce: @MainActor () -> Void = {
            guard !completed else { return }
            completed = true
            completion?()
        }
        super.present(viewControllerToPresent, animated: false) {
            finishOnce()
        }
        if !completed {
            DispatchQueue.main.async { finishOnce() }
        }
    }

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        if let owner {
            owner.handleDismiss(from: self, completion: completion)
            return
        }
        super.dismiss(animated: false, completion: completion)
    }
}
#endif
