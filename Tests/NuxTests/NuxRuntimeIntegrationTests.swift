#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Nux

/// End-to-end standalone iOS runtime tests using real compiled Primer v37 plans
/// (`nux build`), exercising `NuxSession`, reactive `resources`, `(library, name)`
/// extern routing, built-in `nux/app` & `nux/store` adapters, `.unsignedRemoteUnsafe`
/// host extern gating, checkpoint persistence/resume, >220-tick / 440-send endurance,
/// and real Metal Simulator rendering in `NuxViewController` & SwiftUI `NuxView`
/// with zero `Nuxie` import and zero network calls.
@MainActor
final class NuxRuntimeIntegrationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-runtime-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Compiled Standalone Primer v37 Fixtures

    private static let showcasePlanBase64: String = [
        "UFJNUCUAAQAAAAAAAAABAAAAAAAAAAABJQAAAAYAAAAABAAAAAcAAAAAAQAAAAAJAQAAAAEDCAQAAAAHAQAAAAQAAAAACAYA",
        "AAAHBQAAAAIAAAAABwcAAAABAAAAAAkEAAAABgQAAAAEAAAABwgAAAABAAAAAAcJAAAAAAAAAAAJDAAAAAIGCAAAAAMAAAAJ",
        "EAAAAAkDAAAACQ8AAAAHCQAAAAwAAAAABxUAAAADAAAAAAkUAAAABxgAAAABAAAAAAcZAAAAAgAAAAAHGwAAAAAAAAAABxsA",
        "AAAAAAAAAAcbAAAAAAAAAAAHGwAAAAAAAAAABxsAAAABAAAAAAccAAAAAQAAAAAHHQAAAAEAAAAABx4AAAAAAAAAAAceAAAA",
        "AQAAAAAHHwAAAAAAAAAABx8AAAAAAAAAAAcfAAAAAwAAAAAiAAAAAQAAAAYAAAAAAAAAAAYAAAAJAAAAAwAAAAAGAAAACgAA",
        "AAMAAAAABgAAAAsAAAAFAAAAAAYAAAAMAAAABAAAAAAIAAAADQAAAAcAAAAACAAAAA4AAAADAAAAAAkAAAAJAAAABAAAAAAM",
        "AAAAFwAAAAsAAAAAFAAAAAkAAAAEAAAAABQAAAAeAAAABAAAAAAUAAAAHwAAAAQAAAAAFAAAACAAAAAEAAAAABQAAAAhAAAA",
        "CgAAAAAUAAAAIgAAAA8AAAAAFAAAACMAAAARAAAAABQAAAAkAAAACgAAAAAUAAAAJQAAAAoAAAAAFAAAACYAAAASAAAAABQA",
        "AAAnAAAAEgAAAAAUAAAAKAAAABMAAAAAFQAAACoAAAAKAAAAABUAAAArAAAACgAAAAAVAAAALAAAAAoAAAAAFwAAAAkAAAAE",
        "AAAAABgAAAAJAAAABAAAAAAYAAAAMQAAAAQAAAAAHQAAAEQAAAADAAAAAB4AAAAPAAAAAwAAAAAfAAAARwAAAAQAAAAAIQAA",
        "ACkAAAAUAAAAACQAAAAKAAAAAwAAAAAkAAAACwAAAAUAAAAAJAAAAAwAAAAEAAAAAAAAAAALAAAAAAAAAAIAAAAAAAAAAwAA",
        "AAAAAAAEAAAAAAAAAAUAAAALAAAAEwAAAAsAAAAUAAAACwAAABUAAAALAAAAFgAAABAAAAAbAAAAEAAAABwAAAAQAAAAHQAA",
        "AAAAAAACAAAACAAAAAgAAAAAAAAAAgAAAAAAAQAADwAAAAMAAAACAAAAAgAAAAAAAQEBAAAAAAMAAABIAAAAIAAAAAAAAAAB",
        "AAAAOAAAAA8AAAAAAAE2AAAAIgAAAAEAAAAAAAAARwAAAAsAAAAAAAE3AAAAIwAAAAEAAAAAAAAAUgAAAAMAAAAAAAMBAAAA",
        "AAAAAAAAAAABAAAANAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "BAAAAAAAAAD/////AQEBAAAAAAAAAAAIAAAAAAAAADEAAAABBAAAAAAAAAAJAAAAAQQAAAAAAAAAEgAAAAEEAAAAAAAAADUA",
        "AAABBAAAAAAAAAAfAAAAAQQAAAAAAAAAMAAAAAEEAAAAAAAAADYAAAACGQAAAAAAAAA3AAAAAhoAAAAAAAAAAAAAAAIAAAAA",
        "AAAAAAAAADgAAAAcAAAABAAAAAAAAQAAAAABAAAAOQAAACAAAAAYAAAAAAABAAAAAAAAAAAAAAAABgAAAAAAAAACAAAAAAAA",
        "AAAAAAAAAAMAAAAAAAAAAwAAAAAAAAAAAwAAAAsAAAAAAAAAAwAAAAAAAAAADgAAAAQAAAAAAAAAAwIAAAAAAAAAEgAAAAsA",
        "AAAAAAAAAwAAAAAAAAAAHQAAAAQAAAAAAAAAAwQAAAAAAAAAIQAAAAsAAAAsAAAAmQEAAAAAAAIAAAAASO4BAAAAAAIAAAAJ",
        "AAAAAKQBAQAAAAALAAAAAAAAAACZAQALAAAAAgAAAAEBAAAASO4BAAAAAA0AAAACAAAAAIYAAQAAAAAPAAAAAQAAAACHAAEC",
        "AAAAEAAAAAIAAAAAiQABAgAAABIAAAAEAAAAABQAAQQAAAAWAAAAAAAAAAASAAEFAAAAFgAAAAEAAAAAkAABBAAAABcAAAAC",
        "AAAAAJAAAQQAAAAZAAAAAgAAAACcAgECAAAAGwAAAAAAAAAApAEBAAAAABsAAAAAAAAAAJkBABsAAAADAAAAAQIAAABI7gEA",
        "AAAAHgAAAAQAAAAAnAIBAAAAACIAAAACAAAAAKQBAQAAAAAkAAAAAAAAAACZAQAkAAAAAgAAAABI7gEAAAAAJgAAAAIAAAAA",
        "hgABAAAAACgAAAABAAAAAIcAAQIAAAApAAAAAgAAAACJAAECAAAAKwAAAAQAAAAAFAABBAAAAC8AAAAAAAAAABIAAQUAAAAv",
        "AAAAAQAAAACQAAEEAAAAMAAAAAIAAAAAkAABBAAAADIAAAACAAAAAJwCAQIAAAA0AAAAAAAAAACkAQEAAAAANAAAAAAAAAAA",
        "mQEANAAAAAMAAAABAwAAAEjuAQAAAAA3AAAABAAAAACcAgEAAAAAOwAAAAIAAAAApAEBAAAAAD0AAAAAAAAAAJkBAD0AAAAC",
        "AAAAAEjuAQAAAAA/AAAAAgAAAACGAAEAAAAAQQAAAAEAAAAAhwABAgAAAEIAAAACAAAAAIkAAQIAAABEAAAABAAAAAAUAAEE",
        "AAAASAAAAAAAAAAAEgABBQAAAEgAAAABAAAAAJAAAQQAAABJAAAAAgAAAACQAAEEAAAASwAAAAIAAAAAnAIBAgAAAE0AAAAA",
        "AAAAAKQBAQAAAABNAAAAAAAAAABNAAAABAAFTAAAAO4BBwIAAABI7gIBAAAASe4CAQAAAE7uAgIAAABd7gIHAAAAXu4BAAAA",
        "AF/uAQAAyEJg7gIHAAAAYe4BAAAAAGLuAQAAyEIEAAVNAAAA7gEHCgAAAEjuAgAAAABJ7gIBAAAAGQECAAAAABABBwQAAAAM",
        "AQUAAAAAFwEITgAAAHIBAQAAgL+GAQEAAAAAEgEBAACAQSUABAAAAP8hAQJ0aGd3IAEBAADIQyEBAnpzcG8gAQEAAIBBBAAF",
        "TwAAAIEAAggAAADuAQcDAAAASO4CAQAAAEnuAgEAAAC27gIBAAAATu4CAgAAANYDAgEAAADbAwIgAAAABAAFOQAAAO4BBwoA",
        "AABI7gIAAAAASe4CAQAAABkBAgAAAAAQAQcEAAAADAEFUAAAABcBCE4AAAASAQEAAIBBcgEBAACAv4YBAQAAAAAlAAQAAAD/",
        "IQECdGhndyABAQAAyEMhAQJ6c3BvIAEBAACAQQQABVEAAACBAAIIAAAA7gEHAwAAAEjuAgEAAABJ7gIBAAAAtu4CAQAAAE7u",
        "AgIAAADWAwIBAAAA2wMCIAAAAAQABTkAAADuAQcKAAAASO4CAAAAAEnuAgEAAAAZAQIAAAAAEAEHBAAAAAwBBVIAAAAXAQhO",
        "AAAAEgEBAACAQXIBAQAAgL+GAQEAAAAAJQAEAAAA/yEBAnRoZ3cgAQEAAMhDIQECenNwbyABAQAAgEEFAAAAAAAAAAMAAAAE",
        "AAAAEgECAAAAAAMAAAAIAAAAIAECAAAAAAUAAAAEAAAAEgECAAAAAAUAAAAIAAAAIAECAQAAAAEAAAADAAAADAEHAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAASQAAAAAAAEAAABBAAAAQgAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAEAAAAA",
        "CAAAAAAAAAAAAAABAAAAAAAAAAAIAAAAAAAAAAFVAAAABgAAAAAAAAAAAAFbAAAABgAAAAAAAAAAAAFhAAAACQAAAAAAAAAA",
        "AAFqAAAACgAAAAAAAAAAAAF0AAAACgAAAAAAAAAAAAF+AAAACQAAAAAAAAAAAAIBAAAACQAAAAAAAAAAAAAAAgIAAAAJAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAgAAAEAAAAAbAAAAAgYAAAAAAAAAAAAAAAAAAwAAAEAAAAAcAAAAAgcAAAAAAAAA",
        "AAAAAAAAAQAAAAEBSwAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAACAAAABAAAAAJAAAAAQEEAAAAAQMR",
        "AAAAGAAAAA0AAAABAQwAAAABAxkAAAApAAAAFQAAAAEBFAAAAAEDLQAAAC8AAAAXAAAAAQEEAAAAAQFDAAAAHQAAAAEAAAMR",
        "AAAARQAAAB4AAAABAAABRgAAAB8AAAABAAADGQAAAEoAAAAhAAAAAQEBAAAAAAMtAAAAAQAAAAcAAAABAAAAAQAAAAAAAAAA",
        "AAAAAAAEAAAAEgAAAAAAAAAEAAAABwAAAAAAAAAAAAAAABoAAAABAAAACwAAAAIAAAAAAAAAAAAAAAAuAAAAAgAAAA0AAAAI",
        "AAAAAAAAAAAAAAAAMAAAAAMAAAAVAAAABwAAAAAAAAAAAAAAAAAAAAABAAAAMgAAABgAAAABAQEAAAAAAAAAAAEAAAALAAAA",
        "JGFwcF9vcGVuZWQAAAAAAQAAAAEAAAAAAAAAAABTAAAAAAAAABwAAABjb20uYWNtZS5zdGFuZGFsb25lLnNob3djYXNlCQAA",
        "AGNvbXBsZXRlZAgAAABjYW5jZWxlZAYAAABmYWlsZWQHAAAAcGVuZGluZwYAAABzdGF0dXMGAAAAYm91Z2h0AwAAAG5hdgIA",
        "AABpZAUAAAByb3V0ZQYAAABwYXJhbXMFAAAAcXVlcnkHAAAAZW50cmllcwQAAABuZXh0BAAAAHN0ZXALAAAAbG9va3VwX3Rp",
        "ZXIMAAAAYWNtZS9hY2NvdW50BAAAAHRpZXIHAAAAdW5rbm93bgYAAABwcm9tcHQHAAAAZ3JhbnRlZAYAAABkZW5pZWQFAAAA",
        "c3RhdGUSAAAAbm90aWZpY2F0aW9uU3RhdHVzBwAAAG51eC9hcHAFAAAAbm90aWYKAAAAZnJlZV90cmlhbA0AAABwYXlfYXNf",
        "eW91X2dvDAAAAHBheV91cF9mcm9udAUAAAB0aXRsZQUAAABwcmljZQYAAABwZXJpb2QJAAAAcGVyX21vbnRoBQAAAG93bmVk",
        "BQAAAG9mZmVyCwAAAG9mZmVyX3ByaWNlDAAAAG9mZmVyX3BlcmlvZAsAAABvZmZlcl91bml0cw0AAABvZmZlcl9wZXJpb2Rz",
        "DgAAAG9mZmVyX2VsaWdpYmxlBwAAAHByb2R1Y3QDAAAAaW9zBwAAAGFuZHJvaWQDAAAAd2ViCQAAAG51eC9zdG9yZQMAAABw",
        "cm8NAAAAb3B0aW9uYWxfaGludAQAAABoaW50BAAAAG5hbWUPAAAAY3VycmVudF9hY2NvdW50DAAAAGNvbS5hY21lLnBybwQA",
        "AABIb21lCgAAAG5vdGlmU3RhdGUDAAAAYnV5BgAAAGZpbmlzaAkAAABmb250LXNpemUEAAAAdGV4dAgAAABXZWxjb21lIAIA",
        "AAAgKAcAAAApIHRpZXI9BwAAACBub3RpZj0HAAAAIHByaWNlPQYAAAAgaGludD0DAAAAdGFwBAAAAGhvbWUBAAAALwoAAABz",
        "eW5jX2JhZGdlBQAAAGNvdW50DwAAAHNhdmVfb25ib2FyZGluZwkAAABvcGVuX2xpbmsDAAAAdXJsBAAAAG9wZW4bAAAAaHR0",
        "cHM6Ly9udXhpZS5pby9zdGFuZGFsb25lCAAAAHB1cmNoYXNlCwAAACRhcHBfb3BlbmVkBgAAAGNvbHVtbggAAABncmVldGlu",
        "ZwYAAABTeXN0ZW0GAAAAYnV0dG9uAwAAAEJ1eQQAAABkb25lBAAAAERvbmWHAAAANQEwAQAAAAAAAAAAMEYAAAAALgMAAAAs",
        "BAAAAAcAAAAAHAAACgEAMAoAADADMwAAAAkDMwAAAAkDMwAAAAkKAwAwRgAAAAAuAwAAACwEAAAABwEAAAAcAAAKAQAwSwIB",
        "AAAAAAAA8D8gMAM6AAAAGQAAKwM7AAAAKxkBACsDPAAAACsZAgArAz0AAAArGQMAKwM+AAAAKxkEACsDPwAAACsZBQArMAEA",
        "AAAAAADwPwoBAD0EAAAADAEAAAAKAQA9BQAAAANJAAAACgEAPQYAAAAMAAAAADUCAAAAAAAANQM2AAAAAAQwFgIAAAAtCQAA",
        "ABICAAAALgUAAAAsBgAAAAcCAAAACgEAPgcAAAAAAAAALAkAAAAEMDsEMEYAAAAALgMAAAAsBAAAAAcDAAAAHAEAMEYAAAAA",
        "LgMAAAAsBAAAAAcEAAAAHAAAMBYAAAAALQcAAAASAAAAAC4FAAAALAYAAAAHBQAAACwIAAAAAxMAAAAwFgEAAAAtCAAAABIB",
        "AAAALgUAAAAsBgAAAAcGAAAAHAAALAkAAAADEwAAADAWAgAAAC0IAAAAEgIAAAAuBQAAACwGAAAABwcAAAAcAgAsCQAAAAMT",
        "AAAAMBYDAAAALQcAAAASAwAAAC4FAAAALAYAAAAHCAAAACwIAAAAAxMAAAAwCQAAAAYCAAAAAwAAAAADAAAAAAYCAAAAAwAA",
        "AAADAAAAAAYMAAAAAwAAAAADAAAAAAMAAAAAAwAAAAAEAgAEBAQEBAQGAgAAAAMAAAAAAwAAAAAGAgAAAAMAAAAAAwAAAAAD",
        "AAAAAAYBAAAAAwcAAAB1bmtub3duBgwAAAADAAAAAAMAAAAAAwAAAAADAAAAAAQCAAQEBAQEBAMAAAAA"
    ].joined()

    private static let endurancePlanBase64: String = [
        "UFJNUCUAAQAAAAAAAAABAAAAAAAAAAABDwAAAAEDCAEAAAAHAAAAAAQAAAAACAMAAAAHBAAAAAIAAAAABwYAAAAAAAAAAAcG",
        "AAAAAAAAAAAHBgAAAAAAAAAABwYAAAABAAAAAAcHAAAAAQAAAAAHCAAAAAAAAAAABwgAAAAAAAAAAAcIAAAAAAAAAAAHCAAA",
        "AAMAAAAACwAAAAMAAAADAAAAAAAAAAADAAAABAAAAAAAAAAAAwAAAAUAAAACAAAAAAMAAAAGAAAAAQAAAAAFAAAABwAAAAQA",
        "AAAABQAAAAgAAAAAAAAAAAkAAAAUAAAAAAAAAAAKAAAAFgAAAAEAAAAADgAAAAQAAAAAAAAAAA4AAAAFAAAAAgAAAAAOAAAA",
        "BgAAAAEAAAAAAAAAAAAAAAAAAAAAAgAAAAIAAAAFAAAAAAAAAAIAAAAAAAEAAAkAAAAAAAAAAgAAAAIAAAAAAAEBAQAAAAAE",
        "AAAAEgAAAAgAAAAAAAAAAQAAAA0AAAAGAAAAAAABGAAAAAsAAAABAAAAAQAAABMAAAAMAAAAAAABCwAAAAwAAAACAAAAAAAA",
        "AB8AAAADAAAAAAADHQAAAA0AAAACAAAAAAAAADgAAAACAAAAAAADAgAAAAAAAAAAAAAAAQAAAAEAAAABAAAACgAAAAAAAAAC",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAAAAAAD/////AQEBAAAAAAAA",
        "AAACAAAAAAAAAAkAAAABAAAAAAAAAAALAAAAAgYAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAwAAAAEAAAABAAAAAAAAQAAAAAB",
        "AAAADQAAAAgAAAAFAAAAAAABAAAAAAAAAAAAAAAABAAAAAAAAAACAAAAAAAAAAAAAAAAAAMAAAAAAAAAAwAAAAAAAAAAAwAA",
        "AAsAAAAAAAAAAwAAAAAAAAAADgAAAAQAAAAAAAAAAwIAAAAAAAAAEgAAAAsAAAAdAAAAmQEAAAAAAAIAAAAASO4BAAAAAAIA",
        "AAAJAAAAAKQBAQAAAAALAAAAAAAAAACZAQALAAAAAgAAAAEBAAAASO4BAAAAAA0AAAACAAAAAIYAAQAAAAAPAAAAAQAAAACH",
        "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"
    ].joined()


    private func loadSignedArchiveBundle(
        planBase64: String,
        bundleId: String,
        trustOverride: NuxTrustPolicy? = nil
    ) async throws -> NuxLoadedBundle {
        let planBytes = try XCTUnwrap(Data(base64Encoded: planBase64))
        let (priv, rawPub) = try NuxTestFixtures.makeKeyPair(seedByte: 0x42)
        let pub = try NuxPublicKey(id: "standalone-test-key", rawBytes: rawPub.rawBytes)
        let manifestBytes = try NuxTestFixtures.makeManifestBytes(
            bundleId: bundleId,
            version: 1,
            planBytes: planBytes
        )
        let signatureBytes = try NuxTestFixtures.signManifest(
            manifestBytes: manifestBytes,
            signers: [("standalone-test-key", priv, "2026-12-16T00:00:00Z")]
        )
        let archiveBytes = try NuxTestFixtures.makeBundleArchive(
            manifestBytes: manifestBytes,
            signatureBytes: signatureBytes,
            planBytes: planBytes
        )
        let archiveURL = tempRoot.appendingPathComponent("\(bundleId)-\(UUID().uuidString).nux")
        try archiveBytes.write(to: archiveURL)

        let loader = NuxLoader(cacheDirectory: tempRoot.appendingPathComponent("cache-\(UUID().uuidString)"))
        let trust = trustOverride ?? .signed(publicKeys: [pub], bundleId: bundleId, minimumVersion: 1)
        return try await loader.load(.archive(url: archiveURL, trust: trust))
    }

    private func waitUntil(
        _ description: @autoclosure () -> String,
        timeout: TimeInterval = 5.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description())")
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 1. Full Standalone Lifecycle, Reactive Resources, Externs & Unhandled Refusal

    func testStandaloneSessionFullLifecycleReactiveResourcesExternsAndUnhandledRefusal() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.showcasePlanBase64,
            bundleId: "com.acme.standalone.showcase"
        )

        let tierCalls = ThreadSafeList<String>()
        let badgeCalls = ThreadSafeList<Double>()
        let saveStepCalls = ThreadSafeList<Double>()
        let openedURLs = ThreadSafeList<URL>()
        let notifCalls = ThreadSafeCounter()
        let productCalls = ThreadSafeList<String>()
        let outcomes = ThreadSafeList<NuxOutcome>()

        let app = NuxDefaultAppAdapter(
            openLink: { url in
                openedURLs.append(url)
                return true
            },
            notificationStatus: {
                notifCalls.increment()
                return .granted
            }
        )
        let store = IntegrationMockStore(
            products: [
                "com.acme.pro": NuxStoreProduct(
                    id: "com.acme.pro",
                    title: "Pro Monthly",
                    price: "$9.99",
                    period: "month",
                    perMonth: "$9.99",
                    owned: false
                ),
            ],
            onProductFetch: { id in productCalls.append(id) }
        )

        let config = NuxConfiguration(
            resources: [
                "current_account": .record(["id": .string("u1"), "name": .string("Alex")]),
            ],
            app: app,
            store: store,
            sendHandlers: [
                NuxExternKey(library: "acme/account", name: "sync_badge"): { args in
                    if case .number(let n)? = args["count"] { badgeCalls.append(n) }
                    return .ok()
                },
                NuxExternKey(library: nil, name: "save_onboarding"): { args in
                    if case .number(let step)? = args["step"] { saveStepCalls.append(step) }
                    return .ok()
                },
            ],
            sourceHandlers: [
                NuxExternKey(library: "acme/account", name: "lookup_tier"): { args in
                    let id = if case .string(let s)? = args["id"] { s } else { "" }
                    tierCalls.append(id)
                    return .ok(.string(id == "u2" ? "enterprise" : "pro"))
                },
                // Deliberately omit local `optional_hint` so it exercises structured `unhandled_extern` refusal.
            ],
            onOutcome: { outcome in
                outcomes.append(outcome)
            }
        )

        let session = try NuxSession(bundle: loaded, configuration: config)
        XCTAssertEqual(session.declaredResourceNames, ["current_account"])
        XCTAssertEqual(session.declaredClientStartEvents, ["$app_opened"])

        // Pre-start setResource update must override configuration.resources on startup.
        try await session.setResource(
            "current_account",
            value: .record(["id": .string("u1"), "name": .string("Alex-PreStart")]),
            now: 900
        )

        try await session.startForTesting(now: 1_000)
        let sessionUsesSharedRenderer = await session.edgeUsesSharedRendererForTesting()
        XCTAssertTrue(
            sessionUsesSharedRenderer,
            "NuxSession must configure NuxMachineEdge with defaultEngineStepDeadline to share NuxieNativeSharedRenderer.shared"
        )

        try await waitUntil("all initial standalone externs invoked (badge=\(badgeCalls.snapshot()), save=\(saveStepCalls.snapshot()), links=\(openedURLs.snapshot().count), tier=\(tierCalls.snapshot()), notif=\(notifCalls.value), product=\(productCalls.snapshot()), outcome=\(String(describing: session.outcome)))") {
            badgeCalls.snapshot() == [1]
                && saveStepCalls.snapshot() == [0]
                && openedURLs.snapshot().map(\.absoluteString) == ["https://nuxie.io/standalone"]
                && tierCalls.snapshot().contains("u1")
                && notifCalls.value >= 1
                && productCalls.snapshot().contains("com.acme.pro")
        }

        // Unhandled `optional_hint` MUST refuse cleanly without faulting the session.
        XCTAssertNil(session.outcome)
        XCTAssertTrue(session.isOpen)
        let initialRefusal = try await session.takeRoundRefusal()
        XCTAssertNil(initialRefusal)

        // Reactive `setResource` updates `current_account` and triggers a fresh `lookup_tier(id="u2")`.
        try await session.setResource(
            "current_account",
            value: .record(["id": .string("u2"), "name": .string("Sam")]),
            now: 2_000
        )
        try await waitUntil("reactive lookup_tier for u2") {
            tierCalls.snapshot().contains("u2")
        }
        XCTAssertNil(session.outcome)

        await session.dismiss(reason: "host-complete")
        XCTAssertEqual(session.outcome, .dismissed(reason: "host-complete"))
        XCTAssertEqual(outcomes.snapshot(), [.dismissed(reason: "host-complete")])
        XCTAssertFalse(session.isOpen)
    }

    // MARK: - 2. .unsignedRemoteUnsafe Blocks All Host Externs

    func testStandaloneSessionUnsignedRemoteUnsafeBlocksAllHostExterns() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.showcasePlanBase64,
            bundleId: "com.acme.standalone.untrusted",
            trustOverride: .unsignedRemoteUnsafe()
        )
        XCTAssertFalse(loaded.allowsHostExterns)
        XCTAssertFalse(loaded.trustsNativeShaders)
        XCTAssertFalse(loaded.trustsScripts)

        let anyHostCallCount = ThreadSafeCounter()
        let app = NuxDefaultAppAdapter(
            openLink: { _ in
                anyHostCallCount.increment()
                return true
            },
            notificationStatus: {
                anyHostCallCount.increment()
                return .granted
            }
        )
        let store = IntegrationMockStore(
            products: [:],
            onProductFetch: { _ in anyHostCallCount.increment() }
        )
        let config = NuxConfiguration(
            resources: [
                "current_account": .record(["id": .string("u1"), "name": .string("Alex")]),
            ],
            app: app,
            store: store,
            sendHandlers: [
                NuxExternKey(library: "acme/account", name: "sync_badge"): { _ in
                    anyHostCallCount.increment()
                    return .ok()
                },
                NuxExternKey(library: nil, name: "save_onboarding"): { _ in
                    anyHostCallCount.increment()
                    return .ok()
                },
            ],
            sourceHandlers: [
                NuxExternKey(library: "acme/account", name: "lookup_tier"): { _ in
                    anyHostCallCount.increment()
                    return .ok(.string("pro"))
                },
            ]
        )

        let session = try NuxSession(bundle: loaded, configuration: config)
        try await session.startForTesting(now: 1_000)
        let sessionUsesSharedRenderer = await session.edgeUsesSharedRendererForTesting()
        XCTAssertTrue(
            sessionUsesSharedRenderer,
            "NuxSession must configure NuxMachineEdge with defaultEngineStepDeadline to share NuxieNativeSharedRenderer.shared"
        )
        // Give any async task queues a moment to run and confirm zero host handlers fired.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(anyHostCallCount.value, 0, "No host extern handler may execute under .unsignedRemoteUnsafe")
        await session.close()
    }

    // MARK: - 3. Local Checkpoint Persistence & Kill/Relaunch Resume

    func testStandaloneSessionPersistenceCheckpointSurvivesKillAndRelaunch() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.endurancePlanBase64,
            bundleId: "com.acme.standalone.persist"
        )
        let checkpointURL = tempRoot.appendingPathComponent("persist/state.bin")

        // Launch 1: start and drive 3 ticks (1, 2, 3), saving checkpoint on disk.
        let launch1Pings = ThreadSafeList<Double>()
        let config1 = NuxConfiguration(
            persistenceURL: checkpointURL,
            app: NuxDefaultAppAdapter(openLink: { _ in true }),
            sendHandlers: [
                NuxExternKey(library: nil, name: "record_ping"): { args in
                    if case .number(let n)? = args["n"] { launch1Pings.append(n) }
                    return .ok()
                },
            ]
        )
        let session1 = try NuxSession(bundle: loaded, configuration: config1)
        try await session1.startForTesting(now: 1_000)
        for step in 1...3 {
            await session1.driveWakeForTesting(now: 1_000 + Int64(step) * 10)
        }
        try await waitUntil("launch 1 recorded 3 pings") {
            launch1Pings.snapshot().count == 3
        }
        // Primer action arguments observe pre-commit state: ticks 0 -> 1 -> 2 before incrementing.
        XCTAssertEqual(launch1Pings.snapshot(), [0, 1, 2])
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointURL.path))
        await session1.close()

        // Launch 2: fresh NuxSession pointing at same checkpointURL resumes at ticks == 3!
        let launch2Pings = ThreadSafeList<Double>()
        let config2 = NuxConfiguration(
            persistenceURL: checkpointURL,
            app: NuxDefaultAppAdapter(openLink: { _ in true }),
            sendHandlers: [
                NuxExternKey(library: nil, name: "record_ping"): { args in
                    if case .number(let n)? = args["n"] { launch2Pings.append(n) }
                    return .ok()
                },
            ]
        )
        let session2 = try NuxSession(bundle: loaded, configuration: config2)
        try await session2.startForTesting(now: 1_035)
        try await waitUntil("launch 2 reported persisted nextWakeAt") {
            session2.nextWakeAt != nil
        }
        let wakeAt = try XCTUnwrap(session2.nextWakeAt)
        await session2.driveWakeForTesting(now: wakeAt)
        try await waitUntil("launch 2 resumed and recorded tick index 3") {
            launch2Pings.snapshot() == [3]
        }
        XCTAssertNil(session2.outcome)
        // Explicit dismiss clears checkpoint so a third launch starts fresh at tick 0 (not 4).
        await session2.dismiss(reason: "done-with-flow")
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))

        let launch3Pings = ThreadSafeList<Double>()
        let config3 = NuxConfiguration(
            persistenceURL: checkpointURL,
            app: NuxDefaultAppAdapter(openLink: { _ in true }),
            sendHandlers: [
                NuxExternKey(library: nil, name: "record_ping"): { args in
                    if case .number(let n)? = args["n"] { launch3Pings.append(n) }
                    return .ok()
                },
            ]
        )
        let session3 = try NuxSession(bundle: loaded, configuration: config3)
        try await session3.startForTesting(now: 5_000)
        await session3.driveWakeForTesting(now: 5_010)
        try await waitUntil("launch 3 started fresh at tick index 0 after dismiss") {
            launch3Pings.snapshot() == [0]
        }
        await session3.close()
    }

    func testStandaloneSessionSchedulesWallClockWakesAutomatically() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.endurancePlanBase64,
            bundleId: "com.acme.standalone.autotimer"
        )
        let pings = ThreadSafeList<Double>()
        let config = NuxConfiguration(
            app: NuxDefaultAppAdapter(openLink: { _ in true }),
            sendHandlers: [
                NuxExternKey(library: nil, name: "record_ping"): { args in
                    if case .number(let n)? = args["n"] { pings.append(n) }
                    return .ok()
                },
            ]
        )
        let session = try NuxSession(bundle: loaded, configuration: config)
        // Start with wall clock (now == nil) — NuxSession's own wake scheduler must advance ticks.
        try await session.start()
        try await waitUntil("wall-clock wake scheduler delivered >= 3 ticks automatically") {
            pings.snapshot().count >= 3
        }
        XCTAssertEqual(Array(pings.snapshot().prefix(3)), [0, 1, 2])
        XCTAssertNil(session.outcome)
        await session.close()
    }

    func testStartupValidationFailureEmitsTerminalOutcomeAndPreMountDismissClearsCheckpoint() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.showcasePlanBase64,
            bundleId: "com.acme.standalone.r2"
        )
        let outcomes = ThreadSafeList<NuxOutcome>()
        let session = try NuxSession(
            bundle: loaded,
            configuration: NuxConfiguration(
                resources: ["current_account": .record(["id": .string("u1"), "name": .string("Alex")])],
                onOutcome: { outcomes.append($0) }
            )
        )
        do {
            try await session.start(arguments: ["bad": .record([:])])
            XCTFail("Expected invalidValue for non-scalar start argument")
        } catch let error as NuxError {
            guard case .invalidValue = error else {
                return XCTFail("Expected invalidValue, got \(error)")
            }
        }
        XCTAssertEqual(outcomes.snapshot().count, 1)
        if case .failed(.invalidValue)? = session.outcome {
            // expected
        } else {
            XCTFail("Expected terminal .failed(.invalidValue) outcome, got \(String(describing: session.outcome))")
        }

        // Dismissing a controller before mounting still deletes any pre-existing checkpoint file.
        let cpURL = tempRoot.appendingPathComponent("premount/state.bin")
        try FileManager.default.createDirectory(at: cpURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale-checkpoint".utf8).write(to: cpURL)
        let vc = NuxViewController(
            loadedBundle: loaded,
            configuration: NuxConfiguration(persistenceURL: cpURL)
        )
        await vc.dismissExperience()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpURL.path))
    }

    // MARK: - 4. >200-Step / 440-Send Local Endurance (Zero MAX_SENDS / TooMuchUnsaid)

    func testStandaloneEnduranceOver220TicksAnd440UnawaitedSends() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.endurancePlanBase64,
            bundleId: "com.acme.standalone.endurance"
        )
        let pingCount = ThreadSafeCounter()
        let maxPing = ThreadSafeMax()
        let linkCount = ThreadSafeCounter()

        let config = NuxConfiguration(
            app: NuxDefaultAppAdapter(openLink: { _ in
                linkCount.increment()
                return true
            }),
            sendHandlers: [
                NuxExternKey(library: nil, name: "record_ping"): { args in
                    pingCount.increment()
                    if case .number(let n)? = args["n"] { maxPing.observe(n) }
                    return .ok()
                },
            ]
        )

        let session = try NuxSession(bundle: loaded, configuration: config)
        try await session.startForTesting(now: 10_000)

        // Drive 220 ticks => 440 unawaited client sends (220 record_ping + 220 open_link).
        for step in 1...220 {
            await session.driveWakeForTesting(now: 10_000 + Int64(step) * 10)
        }

        try await waitUntil("all 220 pings and 220 open_links settled") {
            pingCount.value == 220 && linkCount.value == 220
        }
        XCTAssertEqual(maxPing.value, 219)
        XCTAssertNil(session.outcome, "Standalone session must not fault after 440 unawaited sends")
        let refusal = try await session.takeRoundRefusal()
        XCTAssertNil(refusal)
        await session.close()
    }

    // MARK: - 5. Inline NuxViewController, SwiftUI NuxView & Sequential Modal NuxPresenter

    func testInlineNuxViewControllerSwiftUINuxViewAndModalPresenterLifecycle() async throws {
        let loaded = try await loadSignedArchiveBundle(
            planBase64: Self.showcasePlanBase64,
            bundleId: "com.acme.standalone.uikit"
        )

        // Part A: UIKit NuxViewController embedded inline inside a UIWindow.
        let tierCalls = ThreadSafeList<String>()
        let outcomes = ThreadSafeList<NuxOutcome>()
        let config = NuxConfiguration(
            resources: [
                "current_account": .record(["id": .string("u1"), "name": .string("Alex")]),
            ],
            presentationMode: .inlineOnly,
            app: NuxDefaultAppAdapter(
                openLink: { _ in true },
                notificationStatus: { .granted }
            ),
            store: IntegrationMockStore(products: [
                "com.acme.pro": NuxStoreProduct(id: "com.acme.pro", title: "Pro", price: "$9.99"),
            ]),
            sendHandlers: [
                NuxExternKey(library: "acme/account", name: "sync_badge"): { _ in .ok() },
                NuxExternKey(library: nil, name: "save_onboarding"): { _ in .ok() },
            ],
            sourceHandlers: [
                NuxExternKey(library: "acme/account", name: "lookup_tier"): { args in
                    if case .string(let id)? = args["id"] { tierCalls.append(id) }
                    return .ok(.string("pro"))
                },
            ],
            onOutcome: { outcome in outcomes.append(outcome) }
        )

        let nuxVC = NuxViewController(loadedBundle: loaded, configuration: config)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = nuxVC
        window.makeKeyAndVisible()
        defer {
            nuxVC.teardown()
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntil("inline NuxViewController embeds child segment and draws >= 1 Metal frame (children=\(nuxVC.children.count), frames=\(nuxVC.renderedFramesCountForTesting), status=\(nuxVC.presenterStatusDescriptionForTesting), outcomes=\(outcomes.snapshot()))") {
            nuxVC.view.layoutIfNeeded()
            nuxVC.tickFrameForTesting()
            return !nuxVC.children.isEmpty
                && nuxVC.presentedViewController == nil
                && tierCalls.snapshot().contains("u1")
                && nuxVC.renderedFramesCountForTesting >= 1
        }
        let hasLivePlayer = await nuxVC.hasLiveScreenPlayerForTesting()
        XCTAssertTrue(hasLivePlayer, "Inline NuxViewController must open a live NuxieNativeRuntime player")
        let usesSharedRenderer = try await nuxVC.screenUsesSharedRendererForTesting()
        XCTAssertTrue(usesSharedRenderer, "Inline NuxViewController must share NuxieNativeSharedRenderer.shared")

        // Rejected unknown resource update must not terminate the live view or block subsequent valid updates.
        nuxVC.updateResources([
            "unknown_resource_name": .string("ignored"),
            "current_account": .record(["id": .string("u2"), "name": .string("Taylor")]),
        ])
        try await waitUntil("NuxViewController reactive update triggers lookup_tier(u2) (tiers=\(tierCalls.snapshot()), status=\(nuxVC.presenterStatusDescriptionForTesting), outcomes=\(outcomes.snapshot()))") {
            nuxVC.tickFrameForTesting()
            return tierCalls.snapshot().contains("u2")
        }
        XCTAssertTrue(outcomes.snapshot().isEmpty, "Recoverable unknown resource update must not emit terminal failure")

        // Invalid resource update followed immediately by a corrected value must deliver the corrected value.
        nuxVC.updateResources([
            "current_account": .number(42),
        ])
        nuxVC.updateResources([
            "current_account": .record(["id": .string("u3"), "name": .string("Jordan")]),
        ])
        try await waitUntil("corrected resource u3 reaches lookup_tier after in-flight rejection") {
            nuxVC.tickFrameForTesting()
            return tierCalls.snapshot().contains("u3")
        }

        await nuxVC.dismissExperience()
        XCTAssertEqual(outcomes.snapshot(), [.dismissed(reason: nil)])

        // Part B: Modal NuxPresenter cleanly handles offscreen host failure and pre-mount dismissal
        // (hostless xctest lacks an app render server to pump modal UIViewControllerTransitionCoordinator).
        let offscreenHost = UIViewController()
        let modalOutcomes = ThreadSafeList<NuxOutcome>()
        let modalCP = tempRoot.appendingPathComponent("modal-premount/state.bin")
        try FileManager.default.createDirectory(at: modalCP.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale-modal-cp".utf8).write(to: modalCP)
        let modalConfig = NuxConfiguration(
            resources: ["current_account": .record(["id": .string("m1"), "name": .string("Modal")])],
            persistenceURL: modalCP,
            onOutcome: { modalOutcomes.append($0) }
        )
        let preMountHandle = NuxPresenter.present(loaded, from: offscreenHost, configuration: modalConfig)
        await preMountHandle.dismiss()
        XCTAssertFalse(FileManager.default.fileExists(atPath: modalCP.path))
        XCTAssertEqual(modalOutcomes.snapshot(), [.dismissed(reason: nil)])

        let faultOutcomes = ThreadSafeList<NuxOutcome>()
        _ = NuxPresenter.present(
            loaded,
            from: offscreenHost,
            configuration: NuxConfiguration(
                resources: ["current_account": .record(["id": .string("m2"), "name": .string("Offscreen")])],
                onOutcome: { faultOutcomes.append($0) }
            )
        )
        try await waitUntil("offscreen modal presenter emits edge.no-host failure") {
            faultOutcomes.snapshot().count == 1
        }
        if case .failed(.machineFault(let code, _))? = faultOutcomes.snapshot().first {
            XCTAssertEqual(code, "edge.no-host")
        } else {
            XCTFail("Expected edge.no-host failure, got \(faultOutcomes.snapshot())")
        }

        // Part C: SwiftUI NuxView modifiers & UIHostingController mount.
        let swiftUISaveCalled = ThreadSafeCounter()
        let swiftUITierCalls = ThreadSafeList<String>()
        let swiftUIView = NuxView(
            loadedBundle: loaded,
            resources: [
                "current_account": .record(["id": .string("sw1"), "name": .string("SwiftUI")]),
            ],
            presentationMode: .automatic,
            store: IntegrationMockStore(products: [
                "com.acme.pro": NuxStoreProduct(id: "com.acme.pro", title: "Pro", price: "$9.99"),
            ]),
            app: NuxDefaultAppAdapter(openLink: { _ in true }, notificationStatus: { .granted })
        )
        .onNuxSend("acme/account", "sync_badge") { _ in .ok() }
        .onNuxSend("save_onboarding") { _ in
            swiftUISaveCalled.increment()
            return .ok()
        }
        .onNuxSource("acme/account", "lookup_tier") { args in
            if case .string(let id)? = args["id"] { swiftUITierCalls.append(id) }
            return .ok(.string("starter"))
        }
        .onNuxOutcome { _ in }

        let hostVC = UIHostingController(rootView: swiftUIView)
        let swWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        swWindow.rootViewController = hostVC
        swWindow.makeKeyAndVisible()
        defer {
            swWindow.isHidden = true
            swWindow.rootViewController = nil
        }

        try await waitUntil("SwiftUI NuxView mounts and dispatches custom externs") {
            swiftUISaveCalled.value >= 1 && swiftUITierCalls.snapshot().contains("sw1")
        }

        // Part D: NuxPresentationHandle.teardown() stops an active modal presentation,
        // retires the checkpoint writer without deleting persisted checkpoints, ignores
        // subsequent resource updates / dismiss calls, and emits no spurious terminal outcome.
        let teardownCheckpoint = tempRoot.appendingPathComponent("modal-teardown.bin", isDirectory: false)
        let teardownOutcomes = ThreadSafeList<NuxOutcome>()
        let modalSaveCalled = ThreadSafeCounter()
        let modalTierCalls = ThreadSafeList<String>()
        let modalHost = UIViewController()
        let modalWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        modalWindow.rootViewController = modalHost
        modalWindow.makeKeyAndVisible()
        defer {
            modalWindow.isHidden = true
            modalWindow.rootViewController = nil
        }

        let modalHandle = NuxPresenter.present(
            loaded,
            from: modalHost,
            configuration: NuxConfiguration(
                resources: ["current_account": .record(["id": .string("td1"), "name": .string("Teardown")])],
                persistenceURL: teardownCheckpoint,
                app: NuxDefaultAppAdapter(openLink: { _ in true }, notificationStatus: { .granted }),
                store: IntegrationMockStore(products: [
                    "com.acme.pro": NuxStoreProduct(id: "com.acme.pro", title: "Pro", price: "$9.99"),
                ]),
                sendHandlers: [
                    NuxExternKey(library: "acme/account", name: "sync_badge"): { _ in .ok() },
                    NuxExternKey(name: "save_onboarding"): { _ in
                        modalSaveCalled.increment()
                        return .ok()
                    },
                ],
                sourceHandlers: [
                    NuxExternKey(library: "acme/account", name: "lookup_tier"): { args in
                        if case .string(let id)? = args["id"] { modalTierCalls.append(id) }
                        return .ok(.string("starter"))
                    },
                ],
                onOutcome: { teardownOutcomes.append($0) }
            )
        )
        // Wait until the live modal presenter has presented on UIKit, executed externs, and persisted state.
        try await waitUntil("modal presentation presents, runs externs, and persists checkpoint before teardown") {
            modalHost.presentedViewController != nil
                && modalSaveCalled.value >= 1
                && modalTierCalls.snapshot().contains("td1")
                && FileManager.default.fileExists(atPath: teardownCheckpoint.path)
        }
        XCTAssertFalse(try Data(contentsOf: teardownCheckpoint).isEmpty)
        XCTAssertNotNil(modalHost.presentedViewController)

        modalHandle.teardown()
        // Snapshot after synchronous `checkpointWriter.retireWithoutRemoving()` so
        // pre-teardown live extern replies that landed right before teardown do not
        // race the post-teardown immutability check.
        let persistedBytesAtTeardown = try Data(contentsOf: teardownCheckpoint)
        XCTAssertFalse(persistedBytesAtTeardown.isEmpty)
        // Repeated teardown, post-teardown resource updates, and post-teardown dismiss are safe
        // no-ops that leave the live machine stopped and the persisted checkpoint intact.
        modalHandle.teardown()
        modalHandle.updateResources([
            "current_account": .record(["id": .string("after_teardown"), "name": .string("Ignored")]),
        ])
        await modalHandle.dismiss()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(
            modalTierCalls.snapshot().contains("after_teardown"),
            "NuxPresentationHandle.teardown() must stop the active machine against later resource updates"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: teardownCheckpoint.path),
            "NuxPresentationHandle.teardown() must leave persisted checkpoint intact"
        )
        XCTAssertEqual(
            try Data(contentsOf: teardownCheckpoint),
            persistedBytesAtTeardown,
            "Persisted checkpoint bytes must remain usable after teardown"
        )
        XCTAssertTrue(
            teardownOutcomes.snapshot().isEmpty,
            "NuxPresentationHandle.teardown() must not emit a terminal dismissal outcome"
        )
    }
}

// MARK: - Concurrency-Safe Test Helpers

private struct IntegrationMockStore: NuxStoreDelegate {
    let products: [String: NuxStoreProduct]
    var onProductFetch: (@Sendable (String) -> Void)? = nil

    func product(id: String) async throws -> NuxStoreProduct? {
        onProductFetch?(id)
        return products[id]
    }

    func purchase(productId: String) async -> NuxStorePurchaseStatus {
        .completed
    }

    func restore() async -> NuxStorePurchaseStatus {
        .completed
    }
}

private final class ThreadSafeList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class ThreadSafeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class ThreadSafeMax: @unchecked Sendable {
    private let lock = NSLock()
    private var highest: Double = 0

    func observe(_ value: Double) {
        lock.lock()
        if value > highest { highest = value }
        lock.unlock()
    }

    var value: Double {
        lock.lock()
        defer { lock.unlock() }
        return highest
    }
}
#endif
