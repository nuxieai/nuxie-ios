import CryptoKit
import Foundation
import XCTest
@testable import Nux

final class NuxLoaderTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-loader-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Tier (b): Immutable App Bundle Containment & Symlink Rejection

    func testAppBundleLoadsDirectoryAndArchiveAndBlocksEscapesAndSymlinks() async throws {
        let fakeMainBundle = tempRoot.appendingPathComponent("FakeApp.app", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeMainBundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let planBytes = NuxTestFixtures.makePlanBytes()
        let shaderAsset = NuxTestFixtures.AssetFixture(
            path: "shaders/aurora.wgsl",
            kind: "shader",
            contentType: "application/octet-stream",
            bytes: Data([0x00, 0x52, 0x53, 0x54, 0x42, 0x04]),
            shaderSpec: NuxShaderSpec(geometry: "quad", hookKind: "surface", mode: "hook")
        )
        let scriptAsset = NuxTestFixtures.AssetFixture(
            path: "scripts/main.luau",
            kind: "script",
            contentType: "application/octet-stream",
            bytes: Data([0x00, 0x01, 0x02, 0x03]),
            shaderSpec: nil
        )
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            planBytes: planBytes,
            assets: [shaderAsset, scriptAsset]
        )

        // 1. Unpacked directory inside Bundle.main succeeds and trusts shaders + scripts.
        let embeddedDir = fakeMainBundle.appendingPathComponent("onboarding.nux", isDirectory: true)
        try NuxTestFixtures.writeDirectoryBundle(
            at: embeddedDir,
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [shaderAsset, scriptAsset]
        )

        let loader = NuxLoader(
            cacheDirectory: tempRoot.appendingPathComponent("cache"),
            mainBundleURL: { fakeMainBundle }
        )
        let loadedDir = try await loader.load(.appBundle(named: "onboarding.nux", bundleURL: fakeMainBundle))
        XCTAssertEqual(loadedDir.planBytes, planBytes)
        XCTAssertTrue(loadedDir.trustsNativeShaders)
        XCTAssertTrue(loadedDir.trustsScripts)
        let dirShader = try await loadedDir.shaderBytes(for: "shaders/aurora.wgsl")
        XCTAssertEqual(dirShader, shaderAsset.bytes)
        let dirScript = try await loadedDir.scriptBytes(for: "scripts/main.luau")
        XCTAssertEqual(dirScript, scriptAsset.bytes)

        // 2. Single-file .nux archive inside Bundle.main succeeds.
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [shaderAsset, scriptAsset]
        )
        try archiveBytes.write(to: fakeMainBundle.appendingPathComponent("paywall.nux"))
        let loadedArchive = try await loader.load(.appBundle(named: "paywall.nux", bundleURL: fakeMainBundle))
        XCTAssertEqual(loadedArchive.planBytes, planBytes)
        let archiveShader = try await loadedArchive.shaderBytes(for: "shaders/aurora.wgsl")
        XCTAssertEqual(archiveShader, shaderAsset.bytes)

        // 3. Container outside Bundle.main rejected.
        let outsideBundle = outsideDir.appendingPathComponent("evil.nux", isDirectory: true)
        try NuxTestFixtures.writeDirectoryBundle(
            at: outsideBundle,
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [shaderAsset, scriptAsset]
        )
        do {
            _ = try await loader.load(.appBundle(named: "evil.nux", bundleURL: outsideDir))
            XCTFail("Expected outsideAppBundle")
        } catch let error as NuxError {
            guard case .outsideAppBundle = error else {
                return XCTFail("Expected outsideAppBundle, got \(error)")
            }
        }

        // 4. Local directory claiming .appBundle outside Bundle.main rejected.
        do {
            _ = try await loader.load(.localDirectory(url: outsideBundle, trust: .appBundle))
            XCTFail("Expected outsideAppBundle")
        } catch let error as NuxError {
            guard case .outsideAppBundle = error else {
                return XCTFail("Expected outsideAppBundle, got \(error)")
            }
        }

        // 5. Symlink inside Bundle.main pointing outside rejected.
        let symlinkEntry = fakeMainBundle.appendingPathComponent("linked.nux")
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: outsideBundle)
        do {
            _ = try await loader.load(.appBundle(named: "linked.nux", bundleURL: fakeMainBundle))
            XCTFail("Expected symlinkRejected")
        } catch let error as NuxError {
            guard case .symlinkRejected = error else {
                return XCTFail("Expected symlinkRejected, got \(error)")
            }
        }

        // 6. Nested symlink inside an app-bundled folder rejected on read.
        let nestedLinkDir = fakeMainBundle.appendingPathComponent("nested-link.nux", isDirectory: true)
        try NuxTestFixtures.writeDirectoryBundle(
            at: nestedLinkDir,
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [shaderAsset, scriptAsset]
        )
        let targetShaderFile = nestedLinkDir.appendingPathComponent(shaderAsset.key)
        try FileManager.default.removeItem(at: targetShaderFile)
        let externalShader = outsideDir.appendingPathComponent("external.shader")
        try shaderAsset.bytes.write(to: externalShader)
        try FileManager.default.createSymbolicLink(at: targetShaderFile, withDestinationURL: externalShader)

        let loadedNested = try await loader.load(.appBundle(named: "nested-link.nux", bundleURL: fakeMainBundle))
        do {
            _ = try await loadedNested.shaderBytes(for: "shaders/aurora.wgsl")
            XCTFail("Expected symlinkRejected on nested asset read")
        } catch let error as NuxError {
            guard case .symlinkRejected = error else {
                return XCTFail("Expected symlinkRejected, got \(error)")
            }
        }
    }

    // MARK: - Tier (c): Redirect Containment (Cross-Origin, Downgrade, Base-Path, Hops)

    func testRemoteRedirectContainmentAndSameOriginSuccess() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x33)
        let pub = try NuxPublicKey(id: "cdn-key", rawBytes: rawPub.rawBytes)
        let planBytes = NuxTestFixtures.makePlanBytes()
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(planBytes: planBytes)
        let sigBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("cdn-key", priv, "2026-12-16T00:00:00Z")]
        )
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            planBytes: planBytes
        )

        func runRedirectCase(location: String) async -> Error? {
            let testID = UUID().uuidString
            let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { request in
                if request.url?.absoluteString == "https://cdn.acme.com/exp/paywall.nux" {
                    return .redirect(302, location: location)
                }
                return .status(200, body: archiveBytes)
            }
            defer { NuxMockURLProtocol.cleanup(testID: testID) }
            let loader = NuxLoader(
                sessionConfiguration: config,
                cacheDirectory: tempRoot.appendingPathComponent("cache-\(testID)")
            )
            do {
                _ = try await loader.load(.remote(
                    url: URL(string: "https://cdn.acme.com/exp/paywall.nux")!,
                    trust: .signed(publicKeys: [pub]),
                    cache: .networkFirstWithFallback
                ))
                return nil
            } catch {
                return error
            }
        }

        // Cross-origin blocked.
        let crossOrigin = await runRedirectCase(location: "https://evil.example.com/exp/paywall.nux")
        guard case .redirectBlocked = crossOrigin as? NuxError else {
            return XCTFail("Expected redirectBlocked for cross-origin, got \(String(describing: crossOrigin))")
        }

        // HTTPS -> HTTP downgrade blocked.
        let downgrade = await runRedirectCase(location: "http://cdn.acme.com/exp/paywall.nux")
        guard case .redirectBlocked = downgrade as? NuxError else {
            return XCTFail("Expected redirectBlocked for downgrade, got \(String(describing: downgrade))")
        }

        // Base-path escape blocked (/other/ and /exp2/ and /exp/../other/).
        for escape in [
            "https://cdn.acme.com/other/paywall.nux",
            "https://cdn.acme.com/exp2/paywall.nux",
            "https://cdn.acme.com/exp/../other/paywall.nux",
        ] {
            let err = await runRedirectCase(location: escape)
            guard case .redirectBlocked = err as? NuxError else {
                return XCTFail("Expected redirectBlocked for \(escape), got \(String(describing: err))")
            }
        }

        // Same-origin redirect within /exp/ succeeds.
        let ok = await runRedirectCase(location: "https://cdn.acme.com/exp/paywall-v2.nux")
        XCTAssertNil(ok)

        // Redirect hop limit (> 5 hops) blocked.
        let hopTestID = UUID().uuidString
        let hopConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: hopTestID) { request in
            let current = request.url?.lastPathComponent ?? "0.nux"
            let nextNum = (Int(current.replacingOccurrences(of: ".nux", with: "")) ?? 0) + 1
            return .redirect(302, location: "https://cdn.acme.com/exp/\(nextNum).nux")
        }
        defer { NuxMockURLProtocol.cleanup(testID: hopTestID) }
        let hopLoader = NuxLoader(
            sessionConfiguration: hopConfig,
            cacheDirectory: tempRoot.appendingPathComponent("cache-hops")
        )
        do {
            _ = try await hopLoader.load(.remote(
                url: URL(string: "https://cdn.acme.com/exp/0.nux")!,
                trust: .signed(publicKeys: [pub]),
                cache: .networkFirstWithFallback
            ))
            XCTFail("Expected redirectBlocked for hop limit")
        } catch let error as NuxError {
            guard case .redirectBlocked = error else {
                return XCTFail("Expected redirectBlocked, got \(error)")
            }
        }
    }

    // MARK: - Escape Hatch (.unsignedRemoteUnsafe) Hard-Blocks Shaders & Scripts

    func testUnsignedRemoteUnsafeBlocksShadersAndScripts() async throws {
        let planBytes = NuxTestFixtures.makePlanBytes()
        let imageAsset = NuxTestFixtures.AssetFixture(
            path: "assets/logo.png",
            kind: "image",
            contentType: "image/png",
            bytes: Data([0x89, 0x50, 0x4E, 0x47]),
            shaderSpec: nil
        )
        let shaderAsset = NuxTestFixtures.AssetFixture(
            path: "shaders/glow.wgsl",
            kind: "shader",
            contentType: "application/octet-stream",
            bytes: Data([0x00, 0x52, 0x53, 0x54, 0x42]),
            shaderSpec: NuxShaderSpec(geometry: "quad", hookKind: "surface", mode: "hook")
        )
        let scriptAsset = NuxTestFixtures.AssetFixture(
            path: "scripts/logic.luau",
            kind: "script",
            contentType: "application/octet-stream",
            bytes: Data([0x00, 0x0A, 0x0B]),
            shaderSpec: nil
        )
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            planBytes: planBytes,
            assets: [imageAsset, shaderAsset, scriptAsset]
        )
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [imageAsset, shaderAsset, scriptAsset]
        )

        let testID = UUID().uuidString
        let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { _ in
            .status(200, body: archiveBytes)
        }
        defer { NuxMockURLProtocol.cleanup(testID: testID) }

        let loader = NuxLoader(
            sessionConfiguration: config,
            cacheDirectory: tempRoot.appendingPathComponent("cache-unsafe")
        )
        let loaded = try await loader.load(.remote(
            url: URL(string: "https://cdn.acme.com/exp/preview.nux")!,
            trust: .unsignedRemoteUnsafe(),
            cache: .networkFirstWithFallback
        ))
        XCTAssertFalse(loaded.trustsNativeShaders)
        XCTAssertFalse(loaded.trustsScripts)
        XCTAssertFalse(loaded.allowsHostExterns)
        let logoBytes = try await loaded.bytes(for: "assets/logo.png")
        XCTAssertEqual(logoBytes, imageAsset.bytes)

        do {
            _ = try await loaded.shaderBytes(for: "shaders/glow.wgsl")
            XCTFail("Expected untrustedFeature for shader")
        } catch let error as NuxError {
            guard case .untrustedFeature = error else {
                return XCTFail("Expected untrustedFeature, got \(error)")
            }
        }
        // Generic bytes(for:) must also block shaders and scripts under .unsignedRemoteUnsafe.
        do {
            _ = try await loaded.bytes(for: "shaders/glow.wgsl")
            XCTFail("Expected untrustedFeature for generic shader read")
        } catch let error as NuxError {
            guard case .untrustedFeature = error else {
                return XCTFail("Expected untrustedFeature, got \(error)")
            }
        }
        do {
            _ = try await loaded.scriptBytes(for: "scripts/logic.luau")
            XCTFail("Expected untrustedFeature for script")
        } catch let error as NuxError {
            guard case .untrustedFeature = error else {
                return XCTFail("Expected untrustedFeature, got \(error)")
            }
        }
        do {
            _ = try await loaded.bytes(for: "scripts/logic.luau")
            XCTFail("Expected untrustedFeature for generic script read")
        } catch let error as NuxError {
            guard case .untrustedFeature = error else {
                return XCTFail("Expected untrustedFeature, got \(error)")
            }
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        let unsafeMachineSource = loaded.makeMachineByteSource()
        do {
            _ = try await unsafeMachineSource.bytes(for: "scripts/logic.luau")
            XCTFail("Expected untrustedFeature for machine adapter script read")
        } catch let error as NuxError {
            guard case .untrustedFeature = error else {
                return XCTFail("Expected untrustedFeature, got \(error)")
            }
        }
        #endif
    }

    // MARK: - Cache Policies, ETag/304, & Corrupt Cache Eviction + Refetch

    func testRemoteDirectoryCachePoliciesETag304AndCorruptCacheEviction() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x55)
        let pub = try NuxPublicKey(id: "acme-1", rawBytes: rawPub.rawBytes)
        let planBytes = NuxTestFixtures.makePlanBytes(payload: "remote-dir-plan")
        let imgAsset = NuxTestFixtures.AssetFixture(
            path: "assets/hero.png",
            kind: "image",
            contentType: "image/png",
            bytes: Data("png-image-bytes".utf8),
            shaderSpec: nil
        )
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            bundleId: "com.acme.dir",
            version: 1,
            planBytes: planBytes,
            assets: [imgAsset]
        )
        let sigBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("acme-1", priv, "2026-12-16T00:00:00Z")]
        )

        let offlineFlag = OfflineSwitch()
        let testID = UUID().uuidString
        let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { request in
            if offlineFlag.isOffline {
                return .error(URLError(.notConnectedToInternet))
            }
            let path = request.url?.path ?? ""
            if path.hasSuffix("/manifest.json") {
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"v1-etag\"" {
                    return .status(304, headers: ["ETag": "\"v1-etag\""])
                }
                return .status(200, headers: ["ETag": "\"v1-etag\""], body: manifestBytes)
            }
            if path.hasSuffix("/signature.json") {
                return .status(200, body: sigBytes)
            }
            if path.hasSuffix("/plan.bin") {
                return .status(200, body: planBytes)
            }
            if path.hasSuffix("/\(imgAsset.key)") {
                return .status(200, body: imgAsset.bytes)
            }
            return .status(404)
        }
        defer { NuxMockURLProtocol.cleanup(testID: testID) }

        let cacheDir = tempRoot.appendingPathComponent("cache-dir-test", isDirectory: true)
        let loader = NuxLoader(sessionConfiguration: config, cacheDirectory: cacheDir)
        let baseURL = URL(string: "https://cdn.acme.com/bundles/onboarding/")!
        let trust = NuxTrustPolicy.signed(publicKeys: [pub], bundleId: "com.acme.dir", minimumVersion: 1)

        // 1. Initial networkFirstWithFallback populates cache and reads verified asset.
        let first = try await loader.load(.remote(url: baseURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(first.planBytes, planBytes)
        let firstHero = try await first.bytes(for: "assets/hero.png")
        XCTAssertEqual(firstHero, imgAsset.bytes)

        // 2. Second networkFirstWithFallback sends If-None-Match and handles 304 Not Modified.
        let second = try await loader.load(.remote(url: baseURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(second.planBytes, planBytes)
        let reqsAfterSecond = NuxMockURLProtocol.requests(for: testID)
        XCTAssertTrue(reqsAfterSecond.contains { $0.value(forHTTPHeaderField: "If-None-Match") == "\"v1-etag\"" })

        // 3. Offline networkFirstWithFallback + cacheOnly both succeed from verified cache.
        offlineFlag.isOffline = true
        let countBeforeOfflineCacheOnly = NuxMockURLProtocol.requests(for: testID).count
        let cachedOnly = try await loader.load(.remote(url: baseURL, trust: trust, cache: .cacheOnly))
        XCTAssertEqual(cachedOnly.planBytes, planBytes)
        let cachedHero = try await cachedOnly.bytes(for: "assets/hero.png")
        XCTAssertEqual(cachedHero, imgAsset.bytes)
        XCTAssertEqual(NuxMockURLProtocol.requests(for: testID).count, countBeforeOfflineCacheOnly)

        let offlineFallback = try await loader.load(.remote(url: baseURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(offlineFallback.planBytes, planBytes)

        // 4. Corrupt the cached asset blob on disk -> automatic eviction + online refetch recovers cleanly!
        offlineFlag.isOffline = false
        let assetBlobURL = cacheDir.appendingPathComponent("blobs/\(imgAsset.sha256)")
        try Data("CORRUPTED-BLOB".utf8).write(to: assetBlobURL)
        let recovered = try await loader.load(.remote(url: baseURL, trust: trust, cache: .cacheFirstThenRefresh))
        let recoveredHero = try await recovered.bytes(for: "assets/hero.png")
        XCTAssertEqual(recoveredHero, imgAsset.bytes)

        // 5. Corrupt the cached plan blob on disk under cacheOnly -> evicts and throws cacheCorrupt!
        let planBlobURL = cacheDir.appendingPathComponent("blobs/\(NuxTestFixtures.sha256Hex(planBytes))")
        try Data("CORRUPTED-PLAN".utf8).write(to: planBlobURL)
        do {
            _ = try await loader.load(.remote(url: baseURL, trust: trust, cache: .cacheOnly))
            XCTFail("Expected cacheCorrupt")
        } catch let error as NuxError {
            guard case .cacheCorrupt = error else {
                return XCTFail("Expected cacheCorrupt, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: planBlobURL.path))
    }

    // MARK: - Opt-In Monotonic Anti-Rollback

    func testOptInMonotonicAntiRollbackRules() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x77)
        let pub = try NuxPublicKey(id: "prod-key", rawBytes: rawPub.rawBytes)
        let storeURL = tempRoot.appendingPathComponent("watermarks/anti-rollback.json")
        let antiRollback = NuxAntiRollbackConfiguration(trustDomain: "com.acme.prod", storageURL: storeURL)
        let trust = NuxTrustPolicy.signed(
            publicKeys: [pub],
            bundleId: "com.acme.paywall",
            antiRollback: antiRollback
        )
        let loader = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-rb"))

        func writeSignedArchive(name: String, version: UInt64, planPayload: String, corruptPlan: Bool = false) throws -> URL {
            let planBytes = NuxTestFixtures.makePlanBytes(payload: planPayload)
            let manifestBytes = try NuxTestFixtures.makeManifestBytes(
                bundleId: "com.acme.paywall",
                version: version,
                planBytes: planBytes
            )
            let sigBytes = try NuxTestFixtures.signManifest(
                manifestBytes: manifestBytes,
                signers: [("prod-key", priv, "2026-12-16T00:00:00Z")]
            )
            let storedPlan = corruptPlan ? NuxTestFixtures.makePlanBytes(payload: "TAMPERED") : planBytes
            let archive = try NuxTestFixtures.makeBundleArchive(
                manifestBytes: manifestBytes,
                signatureBytes: sigBytes,
                planBytes: storedPlan
            )
            let fileURL = tempRoot.appendingPathComponent(name)
            try archive.write(to: fileURL)
            return fileURL
        }

        let v1URL = try writeSignedArchive(name: "v1.nux", version: 1, planPayload: "plan-v1")
        let v2URL = try writeSignedArchive(name: "v2.nux", version: 2, planPayload: "plan-v2")
        let v2MutatedURL = try writeSignedArchive(name: "v2-mutated.nux", version: 2, planPayload: "plan-v2-different")
        let v3URL = try writeSignedArchive(name: "v3.nux", version: 3, planPayload: "plan-v3")
        let v4BadPlanURL = try writeSignedArchive(name: "v4-bad.nux", version: 4, planPayload: "plan-v4", corruptPlan: true)

        // 1. Load v2 -> succeeds and commits watermark 2.
        let loadedV2 = try await loader.load(.archive(url: v2URL, trust: trust))
        XCTAssertEqual(loadedV2.manifest.version, 2)

        // 2. Byte-identical retry of v2 -> succeeds.
        let retryV2 = try await loader.load(.archive(url: v2URL, trust: trust))
        XCTAssertEqual(retryV2.manifest.version, 2)

        // 3. Downgrade to v1 -> rejected with rollbackRejected.
        do {
            _ = try await loader.load(.archive(url: v1URL, trust: trust))
            XCTFail("Expected rollbackRejected for v1 < v2")
        } catch let error as NuxError {
            XCTAssertEqual(error, .rollbackRejected(bundleId: "com.acme.paywall", highestVersion: 2, candidateVersion: 1))
        }

        // 4. Different manifest bytes at same version v2 -> rejected with rollbackRejected.
        do {
            _ = try await loader.load(.archive(url: v2MutatedURL, trust: trust))
            XCTFail("Expected rollbackRejected for mutated v2")
        } catch let error as NuxError {
            XCTAssertEqual(error, .rollbackRejected(bundleId: "com.acme.paywall", highestVersion: 2, candidateVersion: 2))
        }

        // 5. Failed v4 admission (tampered plan.bin) MUST NOT advance watermark!
        do {
            _ = try await loader.load(.archive(url: v4BadPlanURL, trust: trust))
            XCTFail("Expected integrityMismatch for bad v4 plan")
        } catch let error as NuxError {
            guard case .integrityMismatch = error else {
                return XCTFail("Expected integrityMismatch, got \(error)")
            }
        }

        // 6. Upgrade to v3 STILL succeeds (proving failed v4 did not commit watermark 4).
        let loadedV3 = try await loader.load(.archive(url: v3URL, trust: trust))
        XCTAssertEqual(loadedV3.manifest.version, 3)

        // 7. Distinct trust domain maintains an independent watermark (v1 allowed there).
        let otherTrust = NuxTrustPolicy.signed(
            publicKeys: [pub],
            bundleId: "com.acme.paywall",
            antiRollback: NuxAntiRollbackConfiguration(trustDomain: "com.acme.staging", storageURL: storeURL)
        )
        let loadedStagingV1 = try await loader.load(.archive(url: v1URL, trust: otherTrust))
        XCTAssertEqual(loadedStagingV1.manifest.version, 1)
    }

    // MARK: - Tier (a): Loopback HTTP Allowed Only in .development

    func testDevelopmentAllowsLoopbackHTTPAndRejectsNonLoopbackHTTP() async throws {
        let planBytes = NuxTestFixtures.makePlanBytes()
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(planBytes: planBytes)
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes
        )

        let testID = UUID().uuidString
        let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { _ in
            .status(200, body: archiveBytes)
        }
        defer { NuxMockURLProtocol.cleanup(testID: testID) }
        let loader = NuxLoader(
            sessionConfiguration: config,
            cacheDirectory: tempRoot.appendingPathComponent("cache-dev")
        )

        let local = try await loader.load(.remote(
            url: URL(string: "http://127.0.0.1:8080/exp.nux")!,
            trust: .development,
            cache: .networkFirstWithFallback
        ))
        XCTAssertEqual(local.planBytes, planBytes)
        XCTAssertTrue(local.trustsNativeShaders)

        do {
            _ = try await loader.load(.remote(
                url: URL(string: "http://cdn.acme.com/exp.nux")!,
                trust: .development,
                cache: .networkFirstWithFallback
            ))
            XCTFail("Expected invalidURL for non-loopback HTTP")
        } catch let error as NuxError {
            guard case .invalidURL = error else {
                return XCTFail("Expected invalidURL, got \(error)")
            }
        }
    }

    func testRemoteArchiveETag304CorruptCacheRecoveryMissingSignatureAndExtraFiles() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x88)
        let pub = try NuxPublicKey(id: "archive-key", rawBytes: rawPub.rawBytes)
        let planBytes = NuxTestFixtures.makePlanBytes(payload: "archive-ota-v1")
        let shaderAsset = NuxTestFixtures.AssetFixture(
            path: "shaders/card.wgsl",
            kind: "shader",
            contentType: "application/octet-stream",
            bytes: Data([0x00, 0x52, 0x53, 0x54, 0x42]),
            shaderSpec: NuxShaderSpec(geometry: "quad", hookKind: "surface", mode: "hook")
        )
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            bundleId: "com.acme.archive",
            version: 1,
            planBytes: planBytes,
            assets: [shaderAsset]
        )
        let sigBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("archive-key", priv, "2026-12-16T00:00:00Z")]
        )
        let validArchive = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            planBytes: planBytes,
            assets: [shaderAsset]
        )

        // 1. Archive missing signature.json rejected under .signed(...).
        let unsignedArchive = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: nil,
            planBytes: planBytes,
            assets: [shaderAsset]
        )
        let unsignedURL = tempRoot.appendingPathComponent("unsigned.nux")
        try unsignedArchive.write(to: unsignedURL)
        let localLoader = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-arch-local"))
        do {
            _ = try await localLoader.load(.archive(url: unsignedURL, trust: .signed(publicKeys: [pub])))
            XCTFail("Expected missingSignature")
        } catch let error as NuxError {
            XCTAssertEqual(error, .missingSignature)
        }

        // 2. Unreferenced extra file under sha256/ inside archive rejected.
        let extraFileArchive = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: sigBytes,
            planBytes: planBytes,
            assets: [shaderAsset],
            extraEntries: [.init(path: "sha256/unreferenced-blob", data: Data("sneaky".utf8))]
        )
        let extraURL = tempRoot.appendingPathComponent("extra.nux")
        try extraFileArchive.write(to: extraURL)
        do {
            _ = try await localLoader.load(.archive(url: extraURL, trust: .signed(publicKeys: [pub])))
            XCTFail("Expected invalidArchive for unreferenced sha256/ entry")
        } catch let error as NuxError {
            guard case .invalidArchive = error else {
                return XCTFail("Expected invalidArchive, got \(error)")
            }
        }

        // 3. Remote archive ETag/304 + corrupt cached archive eviction and automatic refetch.
        let testID = UUID().uuidString
        let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { request in
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"arch-etag-1\"" {
                return .status(304, headers: ["ETag": "\"arch-etag-1\""])
            }
            return .status(200, headers: ["ETag": "\"arch-etag-1\""], body: validArchive)
        }
        defer { NuxMockURLProtocol.cleanup(testID: testID) }

        let cacheDir = tempRoot.appendingPathComponent("cache-remote-arch", isDirectory: true)
        let loader = NuxLoader(sessionConfiguration: config, cacheDirectory: cacheDir)
        let remoteURL = URL(string: "https://cdn.acme.com/releases/card.nux")!
        let trust = NuxTrustPolicy.signed(publicKeys: [pub], bundleId: "com.acme.archive", minimumVersion: 1)

        let first = try await loader.load(.remote(url: remoteURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(first.planBytes, planBytes)
        let firstShader = try await first.shaderBytes(for: "shaders/card.wgsl")
        XCTAssertEqual(firstShader, shaderAsset.bytes)

        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        let machineSource = first.makeMachineByteSource()
        let machineShader = try await machineSource.shaderBytes(for: "shaders/card.wgsl")
        XCTAssertEqual(machineShader, shaderAsset.bytes)
        #endif

        // 304 Not Modified re-verifies cached archive.
        let second = try await loader.load(.remote(url: remoteURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(second.planBytes, planBytes)
        XCTAssertTrue(NuxMockURLProtocol.requests(for: testID).contains {
            $0.value(forHTTPHeaderField: "If-None-Match") == "\"arch-etag-1\""
        })

        // Corrupt cached archive on disk inside its generation directory; next load evicts and refetches cleanly.
        let bundlesDir = cacheDir.appendingPathComponent("bundles", isDirectory: true)
        let subdirs = try FileManager.default.contentsOfDirectory(at: bundlesDir, includingPropertiesForKeys: nil)
        let bundleCacheDir = try XCTUnwrap(subdirs.first)
        let genDirs = try FileManager.default.contentsOfDirectory(at: bundleCacheDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("gen-") }
        let cachedArchiveFile = try XCTUnwrap(genDirs.first).appendingPathComponent("bundle.nux")
        try Data("NOT-A-VALID-ZIP".utf8).write(to: cachedArchiveFile)

        let recovered = try await loader.load(.remote(url: remoteURL, trust: trust, cache: .networkFirstWithFallback))
        XCTAssertEqual(recovered.planBytes, planBytes)

        // Corrupt ONLY an asset byte inside the cached archive (leaving manifest & plan valid);
        // lazy asset read detects CRC failure, invalidates the cached archive generation + ETag,
        // and recovers the clean asset without getting stuck on 304!
        let genDirsAfter = try FileManager.default.contentsOfDirectory(at: bundleCacheDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("gen-") }
        let liveCachedArchive = try XCTUnwrap(genDirsAfter.first).appendingPathComponent("bundle.nux")
        var archiveMut = try Data(contentsOf: liveCachedArchive)
        let needle = shaderAsset.bytes
        let range = try XCTUnwrap(archiveMut.range(of: needle))
        archiveMut[range.lowerBound] ^= 0xFF
        try archiveMut.write(to: liveCachedArchive)

        let cachedWithCorruptAsset = try await loader.load(.remote(url: remoteURL, trust: trust, cache: .cacheFirstThenRefresh))
        let recoveredShader = try await cachedWithCorruptAsset.shaderBytes(for: "shaders/card.wgsl")
        XCTAssertEqual(recoveredShader, shaderAsset.bytes)
    }

    func testQueryCacheIsolationVersionRefetchFallbackAssetsMacOSResourcesAndCancellation() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0xAA)
        let pub = try NuxPublicKey(id: "q-key", rawBytes: rawPub.rawBytes)

        let planV1 = NuxTestFixtures.makePlanBytes(payload: "plan-v1")
        let planV2 = NuxTestFixtures.makePlanBytes(payload: "plan-v2")
        let lazyImg = NuxTestFixtures.AssetFixture(
            path: "assets/lazy.png",
            kind: "image",
            contentType: "image/png",
            bytes: Data("lazy-png-bytes".utf8),
            shaderSpec: nil
        )
        let manifestV1 = try NuxTestFixtures.makeManifestBytes(bundleId: "com.acme.q", version: 1, planBytes: planV1, assets: [lazyImg])
        let sigV1 = try NuxTestFixtures.signManifest(manifestBytes: manifestV1, signers: [("q-key", priv, "2026-12-16T00:00:00Z")])
        let archiveV1 = try NuxTestFixtures.makeBundleArchive(manifestBytes: manifestV1, signatureBytes: sigV1, planBytes: planV1, assets: [lazyImg])

        let manifestV2 = try NuxTestFixtures.makeManifestBytes(bundleId: "com.acme.q", version: 2, planBytes: planV2, assets: [lazyImg])
        let sigV2 = try NuxTestFixtures.signManifest(manifestBytes: manifestV2, signers: [("q-key", priv, "2026-12-16T00:00:01Z")])
        let archiveV2 = try NuxTestFixtures.makeBundleArchive(manifestBytes: manifestV2, signatureBytes: sigV2, planBytes: planV2, assets: [lazyImg])

        // 1. Distinct query strings isolate remote archive cache keys.
        let qTestID = UUID().uuidString
        let qConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: qTestID) { req in
            if req.url?.query == "v=2" {
                return .status(200, headers: ["ETag": "\"e2\""], body: archiveV2)
            }
            return .status(200, headers: ["ETag": "\"e1\""], body: archiveV1)
        }
        defer { NuxMockURLProtocol.cleanup(testID: qTestID) }
        let qLoader = NuxLoader(sessionConfiguration: qConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-q"))
        let loadedQ1 = try await qLoader.load(.remote(
            url: URL(string: "https://cdn.acme.com/exp/app.nux?v=1")!,
            trust: .signed(publicKeys: [pub]),
            cache: .cacheFirstThenRefresh
        ))
        let loadedQ2 = try await qLoader.load(.remote(
            url: URL(string: "https://cdn.acme.com/exp/app.nux?v=2")!,
            trust: .signed(publicKeys: [pub]),
            cache: .cacheFirstThenRefresh
        ))
        XCTAssertEqual(loadedQ1.manifest.version, 1)
        XCTAssertEqual(loadedQ2.manifest.version, 2)

        // 2. cacheFirstThenRefresh refetches when cached v1 fails raised minimumVersion: 2.
        let versionSwitch = OfflineSwitch() // false -> serve v1, true -> serve v2
        let vTestID = UUID().uuidString
        let vConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: vTestID) { _ in
            .status(200, body: versionSwitch.isOffline ? archiveV2 : archiveV1)
        }
        defer { NuxMockURLProtocol.cleanup(testID: vTestID) }
        let vLoader = NuxLoader(sessionConfiguration: vConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-ver"))
        let vURL = URL(string: "https://cdn.acme.com/exp/versioned.nux")!
        let cachedV1 = try await vLoader.load(.remote(url: vURL, trust: .signed(publicKeys: [pub], minimumVersion: 1), cache: .cacheFirstThenRefresh))
        XCTAssertEqual(cachedV1.manifest.version, 1)
        versionSwitch.isOffline = true
        let upgradedV2 = try await vLoader.load(.remote(url: vURL, trust: .signed(publicKeys: [pub], minimumVersion: 2), cache: .cacheFirstThenRefresh))
        XCTAssertEqual(upgradedV2.manifest.version, 2)

        // 3. networkFirstWithFallback preserves HTTP client on fallback so lazy assets load once online,
        //    AND directory requests preserve query parameters.
        let manifestFails = OfflineSwitch()
        let fTestID = UUID().uuidString
        let fConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: fTestID) { req in
            guard req.url?.query == "tok=secret" else { return .status(403) }
            let path = req.url?.path ?? ""
            if path.hasSuffix("/manifest.json") {
                return manifestFails.isOffline ? .status(503) : .status(200, body: manifestV1)
            }
            if path.hasSuffix("/signature.json") { return .status(200, body: sigV1) }
            if path.hasSuffix("/plan.bin") { return .status(200, body: planV1) }
            if path.hasSuffix("/\(lazyImg.key)") { return .status(200, body: lazyImg.bytes) }
            return .status(404)
        }
        defer { NuxMockURLProtocol.cleanup(testID: fTestID) }
        let fLoader = NuxLoader(sessionConfiguration: fConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-fallback"))
        let dirURL = URL(string: "https://cdn.acme.com/dir/?tok=secret")!
        _ = try await fLoader.load(.remote(url: dirURL, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
        // Manifest endpoint returns 503 -> falls back to cached manifest+plan, but asset endpoint is up.
        manifestFails.isOffline = true
        let fallbackLoaded = try await fLoader.load(.remote(url: dirURL, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
        let lazyBytes = try await fallbackLoaded.bytes(for: "assets/lazy.png")
        XCTAssertEqual(lazyBytes, lazyImg.bytes)

        // 4. Task cancellation throws CancellationError instead of falling back to cache.
        let cancelTestID = UUID().uuidString
        let cancelConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: cancelTestID) { _ in
            .error(URLError(.cancelled))
        }
        defer { NuxMockURLProtocol.cleanup(testID: cancelTestID) }
        let cancelLoader = NuxLoader(sessionConfiguration: cancelConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-fallback"))
        do {
            _ = try await cancelLoader.load(.remote(url: dirURL, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
            XCTFail("Expected CancellationError instead of cache fallback")
        } catch is CancellationError {
            // Expected!
        }

        // 5. macOS-layout app bundle (Contents/Resources/<name>) resolves cleanly inside Bundle.main boundary.
        let macApp = tempRoot.appendingPathComponent("MacApp.app", isDirectory: true)
        let macResources = macApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macResources, withIntermediateDirectories: true)
        try archiveV1.write(to: macResources.appendingPathComponent("embedded.nux"))
        let macLoader = NuxLoader(
            cacheDirectory: tempRoot.appendingPathComponent("cache-mac"),
            mainBundleURL: { macApp }
        )
        let macLoaded = try await macLoader.load(.appBundle(named: "embedded.nux", bundleURL: macApp))
        XCTAssertEqual(macLoaded.planBytes, planV1)
    }

    func testRemoteStreamingSizeCapRejectsOversizedPayload() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x99)
        let pub = try NuxPublicKey(id: "cap-key", rawBytes: rawPub.rawBytes)
        let planBytes = NuxTestFixtures.makePlanBytes(payload: "tiny-plan")
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(planBytes: planBytes)
        let sigBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("cap-key", priv, "2026-12-16T00:00:00Z")]
        )
        let oversizedPlan = Data(repeating: 0x58, count: planBytes.count + 8192)

        let testID = UUID().uuidString
        let config = NuxMockURLProtocol.makeSessionConfiguration(testID: testID) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/manifest.json") { return .status(200, body: manifestBytes) }
            if path.hasSuffix("/signature.json") { return .status(200, body: sigBytes) }
            if path.hasSuffix("/plan.bin") { return .status(200, body: oversizedPlan) }
            return .status(404)
        }
        defer { NuxMockURLProtocol.cleanup(testID: testID) }

        let loader = NuxLoader(
            sessionConfiguration: config,
            cacheDirectory: tempRoot.appendingPathComponent("cache-stream-cap")
        )
        do {
            _ = try await loader.load(.remote(
                url: URL(string: "https://cdn.acme.com/stream/")!,
                trust: .signed(publicKeys: [pub]),
                cache: .networkFirstWithFallback
            ))
            XCTFail("Expected integrityMismatch for oversized plan.bin stream")
        } catch let error as NuxError {
            guard case .integrityMismatch = error else {
                return XCTFail("Expected integrityMismatch, got \(error)")
            }
        }
    }

    func testRound2HardeningWatermarksSharedBlobsArchiveRecoveryCachingAndOfflineCode() async throws {
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0xBB)
        let pub = try NuxPublicKey(id: "r2-key", rawBytes: rawPub.rawBytes)

        let planV1 = NuxTestFixtures.makePlanBytes(payload: "r2-plan-v1")
        let planV2 = NuxTestFixtures.makePlanBytes(payload: "r2-plan-v2")
        let planV3 = NuxTestFixtures.makePlanBytes(payload: "r2-plan-v3")
        let asset = NuxTestFixtures.AssetFixture(
            path: "assets/pic.png",
            kind: "image",
            contentType: "image/png",
            bytes: Data("pic-bytes-12345678".utf8),
            shaderSpec: nil
        )
        func makeSignedArch(version: UInt64, plan: Data, includeAsset: Bool = true) throws -> Data {
            let m = try NuxTestFixtures.makeManifestBytes(
                bundleId: "com.acme.r2",
                version: version,
                planBytes: plan,
                assets: [asset]
            )
            let s = try NuxTestFixtures.signManifest(manifestBytes: m, signers: [("r2-key", priv, "2026-12-16T00:00:00Z")])
            return try NuxTestFixtures.makeBundleArchive(
                manifestBytes: m,
                signatureBytes: s,
                planBytes: plan,
                assets: includeAsset ? [asset] : []
            )
        }

        // 1. Watermark store always reloads from disk under flock (works across distinct store actors/path aliases).
        let wmRealDir = tempRoot.appendingPathComponent("wm-real", isDirectory: true)
        let wmAliasDir = tempRoot.appendingPathComponent("wm-alias", isDirectory: true)
        try FileManager.default.createDirectory(at: wmRealDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: wmAliasDir, withDestinationURL: wmRealDir)
        let storeReal = wmRealDir.appendingPathComponent("watermark-store.json")
        let storeAlias = wmAliasDir.appendingPathComponent("watermark-store.json")
        let a1URL = tempRoot.appendingPathComponent("r2-v1.nux")
        let a2URL = tempRoot.appendingPathComponent("r2-v2.nux")
        let a3URL = tempRoot.appendingPathComponent("r2-v3.nux")
        try makeSignedArch(version: 1, plan: planV1).write(to: a1URL)
        try makeSignedArch(version: 2, plan: planV2).write(to: a2URL)
        try makeSignedArch(version: 3, plan: planV3).write(to: a3URL)

        let wmLoaderA = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-wm-a"))
        let wmLoaderB = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-wm-b"))
        _ = try await wmLoaderA.load(.archive(url: a1URL, trust: .signed(publicKeys: [pub], antiRollback: .init(storageURL: storeReal))))
        _ = try await wmLoaderB.load(.archive(url: a3URL, trust: .signed(publicKeys: [pub], antiRollback: .init(storageURL: storeAlias))))
        do {
            _ = try await wmLoaderA.load(.archive(url: a2URL, trust: .signed(publicKeys: [pub], antiRollback: .init(storageURL: storeReal))))
            XCTFail("Expected rollbackRejected when loading v2 after v3 via aliased store path")
        } catch let error as NuxError {
            XCTAssertEqual(error, .rollbackRejected(bundleId: "com.acme.r2", highestVersion: 3, candidateVersion: 2))
        }

        // 2. Temporary loader retained by archive recovery closure + recovered reader reused (1 refetch, not 2).
        let archV1 = try makeSignedArch(version: 1, plan: planV1)
        let archV2 = try makeSignedArch(version: 2, plan: planV2)
        let recTestID = UUID().uuidString
        let recConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: recTestID) { _ in
            .status(200, headers: ["ETag": "\"r2-e1\""], body: archV1)
        }
        defer { NuxMockURLProtocol.cleanup(testID: recTestID) }
        let recCacheDir = tempRoot.appendingPathComponent("cache-rec", isDirectory: true)
        let recURL = URL(string: "https://cdn.acme.com/r2/app.nux")!
        _ = try await NuxLoader(sessionConfiguration: recConfig, cacheDirectory: recCacheDir).load(
            .remote(url: recURL, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback)
        )
        let recBundleDir = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: recCacheDir.appendingPathComponent("bundles"), includingPropertiesForKeys: nil).first
        )
        let recGenDir = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: recBundleDir, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("gen-") }
        )
        let recArchFile = recGenDir.appendingPathComponent("bundle.nux")
        var corrupted = try Data(contentsOf: recArchFile)
        let range = try XCTUnwrap(corrupted.range(of: asset.bytes))
        corrupted[range.lowerBound] ^= 0xFF
        try corrupted.write(to: recArchFile)

        let ephemeralLoaded = try await NuxLoader(sessionConfiguration: recConfig, cacheDirectory: recCacheDir).load(
            .remote(url: recURL, trust: .signed(publicKeys: [pub]), cache: .cacheFirstThenRefresh)
        )
        let beforeRecoveryRequests = NuxMockURLProtocol.requests(for: recTestID).count
        let firstRead = try await ephemeralLoaded.bytes(for: "assets/pic.png")
        let secondRead = try await ephemeralLoaded.bytes(for: "assets/pic.png")
        XCTAssertEqual(firstRead, asset.bytes)
        XCTAssertEqual(secondRead, asset.bytes)
        // Only one recovery fetch for both reads because the repaired reader was retained.
        XCTAssertEqual(NuxMockURLProtocol.requests(for: recTestID).count, beforeRecoveryRequests + 1)

        // 3. Path with percent-encoded '?' does not collide with query string in remote cache identity.
        let ambigTestID = UUID().uuidString
        let ambigConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: ambigTestID) { req in
            let path = req.url?.path ?? ""
            if path.contains("test?v=1") {
                return .status(200, body: archV2)
            }
            return .status(200, body: archV1)
        }
        defer { NuxMockURLProtocol.cleanup(testID: ambigTestID) }
        let ambigLoader = NuxLoader(sessionConfiguration: ambigConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-ambig"))
        let firstAmbig = try await ambigLoader.load(.remote(
            url: URL(string: "https://cdn.acme.com/test.nux?v=1")!,
            trust: .signed(publicKeys: [pub]),
            cache: .cacheFirstThenRefresh
        ))
        let secondAmbig = try await ambigLoader.load(.remote(
            url: URL(string: "https://cdn.acme.com/test%3Fv=1.nux")!,
            trust: .signed(publicKeys: [pub]),
            cache: .cacheFirstThenRefresh
        ))
        XCTAssertEqual(firstAmbig.manifest.version, 1)
        XCTAssertEqual(secondAmbig.manifest.version, 2)

        // 4. Shared content-addressed blob preserved when another manifest declares wrong sizeBytes.
        let sharedCacheDir = tempRoot.appendingPathComponent("cache-shared", isDirectory: true)
        let validDirManifest = try NuxTestFixtures.makeManifestBytes(bundleId: "com.acme.s1", version: 1, planBytes: planV1)
        let validDirSig = try NuxTestFixtures.signManifest(manifestBytes: validDirManifest, signers: [("r2-key", priv, "2026-12-16T00:00:00Z")])
        let wrongSizeManifestJSON = Data(
            """
            {"assets":[],"bundleId":"com.acme.s2","mode":"standalone","program":{"contentType":"application/octet-stream","key":"plan.bin","sha256":"\(NuxTestFixtures.sha256Hex(planV1))","sizeBytes":\(planV1.count - 2)},"schema":"nux.bundle.v2","version":1}
            """.utf8
        )
        let wrongSizeSig = try NuxTestFixtures.signManifest(manifestBytes: wrongSizeManifestJSON, signers: [("r2-key", priv, "2026-12-16T00:00:00Z")])
        let sharedTestID = UUID().uuidString
        let sharedConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: sharedTestID) { req in
            let p = req.url?.path ?? ""
            if p.hasPrefix("/s1/") {
                if p.hasSuffix("/manifest.json") { return .status(200, body: validDirManifest) }
                if p.hasSuffix("/signature.json") { return .status(200, body: validDirSig) }
                if p.hasSuffix("/plan.bin") { return .status(200, body: planV1) }
            }
            if p.hasPrefix("/s2/") {
                if p.hasSuffix("/manifest.json") { return .status(200, body: wrongSizeManifestJSON) }
                if p.hasSuffix("/signature.json") { return .status(200, body: wrongSizeSig) }
                if p.hasSuffix("/plan.bin") { return .status(200, body: planV1) }
            }
            return .status(404)
        }
        defer { NuxMockURLProtocol.cleanup(testID: sharedTestID) }
        let sharedLoader = NuxLoader(sessionConfiguration: sharedConfig, cacheDirectory: sharedCacheDir)
        _ = try await sharedLoader.load(.remote(url: URL(string: "https://cdn.acme.com/s1/")!, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
        do {
            _ = try await sharedLoader.load(.remote(url: URL(string: "https://cdn.acme.com/s2/")!, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
            XCTFail("Expected integrityMismatch for wrong sizeBytes")
        } catch let error as NuxError {
            guard case .integrityMismatch = error else { return XCTFail("Unexpected error \(error)") }
        }
        let stillCachedS1 = try await sharedLoader.load(.remote(url: URL(string: "https://cdn.acme.com/s1/")!, trust: .signed(publicKeys: [pub]), cache: .cacheOnly))
        XCTAssertEqual(stillCachedS1.planBytes, planV1)

        // 5. Offline lazy asset failure preserves offline URLError through machine adapter.
        let offTestID = UUID().uuidString
        let offSwitch = OfflineSwitch()
        let offManifest = try NuxTestFixtures.makeManifestBytes(bundleId: "com.acme.off", version: 1, planBytes: planV1, assets: [asset])
        let offSig = try NuxTestFixtures.signManifest(manifestBytes: offManifest, signers: [("r2-key", priv, "2026-12-16T00:00:00Z")])
        let offConfig = NuxMockURLProtocol.makeSessionConfiguration(testID: offTestID) { req in
            if offSwitch.isOffline { return .error(URLError(.notConnectedToInternet)) }
            let p = req.url?.path ?? ""
            if p.hasSuffix("/manifest.json") { return .status(200, body: offManifest) }
            if p.hasSuffix("/signature.json") { return .status(200, body: offSig) }
            if p.hasSuffix("/plan.bin") { return .status(200, body: planV1) }
            return .status(404)
        }
        defer { NuxMockURLProtocol.cleanup(testID: offTestID) }
        let offLoader = NuxLoader(sessionConfiguration: offConfig, cacheDirectory: tempRoot.appendingPathComponent("cache-off"))
        let offLoaded = try await offLoader.load(.remote(url: URL(string: "https://cdn.acme.com/off/")!, trust: .signed(publicKeys: [pub]), cache: .networkFirstWithFallback))
        offSwitch.isOffline = true
        do {
            _ = try await offLoaded.bytes(for: "assets/pic.png")
            XCTFail("Expected NuxError.offline")
        } catch let error as NuxError {
            guard case .offline = error else { return XCTFail("Expected offline, got \(error)") }
        }
        #if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        do {
            _ = try await offLoaded.makeMachineByteSource().bytes(for: "assets/pic.png")
            XCTFail("Expected URLError(.notConnectedToInternet)")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .notConnectedToInternet)
        }
        #endif
    }
}

private final class OfflineSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOffline = false
    var isOffline: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isOffline }
        set { lock.lock(); defer { lock.unlock() }; _isOffline = newValue }
    }
}
