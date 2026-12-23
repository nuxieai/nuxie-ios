import Foundation
import XCTest
@testable import Nux
import NuxPermissions
import NuxHealth
import NuxFamilyControls

final class NuxAdaptersAndRouterTests: XCTestCase {

    // MARK: - NuxDefaultAppAdapter URL Validation & Overrides

    func testValidatedLinkURLAcceptsSafeSchemesAndRejectsDangerousOnes() {
        XCTAssertEqual(
            NuxDefaultAppAdapter.validatedLinkURL(from: "https://nuxie.io/docs?ref=standalone")?.absoluteString,
            "https://nuxie.io/docs?ref=standalone"
        )
        XCTAssertEqual(
            NuxDefaultAppAdapter.validatedLinkURL(from: "myapp://settings/billing")?.absoluteString,
            "myapp://settings/billing"
        )
        XCTAssertEqual(
            NuxDefaultAppAdapter.validatedLinkURL(from: "mailto:support@nuxie.io")?.absoluteString,
            "mailto:support@nuxie.io"
        )

        let blocked = [
            "",
            "   ",
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "vbscript:msgbox(1)",
            "blob:https://example.com/123",
            "about:blank",
            "https://",
            "http://",
            "https://example.com/path with space",
            "https://example.com/\nheader",
            "https://example.com/\u{0000}null",
            "123bad://host",
            "custom:",
            "custom://",
        ]
        for raw in blocked {
            XCTAssertNil(NuxDefaultAppAdapter.validatedLinkURL(from: raw), "Expected URL to be rejected: \(raw)")
        }
    }

    func testDefaultAppAdapterInjectableOverrides() async {
        let openedBox = LockedBox<URL?>(nil)
        let adapter = NuxDefaultAppAdapter(
            openLink: { url in
                openedBox.set(url)
                return true
            },
            notificationStatus: { .prompt },
            requestNotificationPermission: { _ in .granted },
            trackingStatus: { .denied },
            requestTrackingPermission: { .denied }
        )

        let target = URL(string: "https://example.com/terms")!
        let opened = await adapter.openLink(target)
        XCTAssertTrue(opened)
        XCTAssertEqual(openedBox.get(), target)
        let notifBefore = await adapter.notificationStatus()
        let notifAfter = await adapter.requestNotificationPermission(provisional: false)
        let attBefore = await adapter.trackingStatus()
        let attAfter = await adapter.requestTrackingPermission()
        XCTAssertEqual(notifBefore, .prompt)
        XCTAssertEqual(notifAfter, .granted)
        XCTAssertEqual(attBefore, .denied)
        XCTAssertEqual(attAfter, .denied)

        // Calling the un-overridden default adapter in a hostless test/preview process
        // (without an .app/.appex bundle proxy) must safely degrade rather than crashing.
        let pathExt = Bundle.main.bundleURL.pathExtension.lowercased()
        if pathExt != "app" && pathExt != "appex" {
            let unoverridden = NuxDefaultAppAdapter()
            let defaultNotifStatus = await unoverridden.notificationStatus()
            let defaultNotifRequest = await unoverridden.requestNotificationPermission(provisional: true)
            XCTAssertEqual(defaultNotifStatus, .unknown)
            XCTAssertEqual(defaultNotifRequest, .unknown)
        }
    }

    // MARK: - NuxStoreProduct Twelve-Field Encoding

    func testStoreProductOrderedPrimerFieldsMatchStoreLibraryLayout() {
        let product = NuxStoreProduct(
            id: "com.acme.pro.annual",
            title: "Pro Annual",
            price: "$59.99",
            period: "year",
            perMonth: "$5.00",
            owned: true,
            offer: NuxStoreOffer(
                kind: .freeTrial,
                price: "$0.00",
                period: "day",
                units: 7,
                periods: 1,
                eligible: true
            )
        )
        XCTAssertEqual(product.orderedPrimerFields, [
            .string("com.acme.pro.annual"),
            .string("Pro Annual"),
            .string("$59.99"),
            .string("year"),
            .string("$5.00"),
            .bool(true),
            .string("free_trial"),
            .string("$0.00"),
            .string("day"),
            .number(7),
            .number(1),
            .bool(true),
        ])

        let minimal = NuxStoreProduct(id: "com.acme.tip", title: "Tip", price: "$1.99")
        XCTAssertEqual(minimal.orderedPrimerFields, [
            .string("com.acme.tip"),
            .string("Tip"),
            .string("$1.99"),
            .string(""),
            .null,
            .bool(false),
            .null,
            .null,
            .null,
            .null,
            .null,
            .null,
        ])
    }

    // MARK: - NuxExternRouter Priority, Isolation & Refusals

    func testExternRouterPriorityCustomOverridesBuiltInAndLibraryScoping() async {
        let openedURLs = LockedBox<[URL]>([])
        let settingsSectionBox = LockedBox<NuxAppSettingsSection?>(nil)
        let provisionalBox = LockedBox<Bool?>(nil)
        let app = NuxDefaultAppAdapter(
            openLink: { url in
                openedURLs.mutate { $0.append(url) }
                return true
            },
            openAppSettings: { section in
                settingsSectionBox.set(section)
                return true
            },
            notificationStatus: { .prompt },
            requestNotificationPermission: { provisional in
                provisionalBox.set(provisional)
                return .granted
            },
            trackingStatus: { .denied },
            requestTrackingPermission: { .denied },
            permissions: MockPermissionsProvider()
        )
        let store = MockStoreDelegate(
            products: [
                "com.acme.pro": NuxStoreProduct(
                    id: "com.acme.pro",
                    title: "Pro",
                    price: "$9.99",
                    period: "month",
                    perMonth: "$9.99",
                    owned: false
                ),
            ],
            purchaseResult: .canceled,
            restoreResult: .completed
        )

        let router = NuxExternRouter(
            sendHandlers: [
                NuxExternKey(library: nil, name: "save_onboarding"): { args in
                    XCTAssertEqual(args["step"], .number(2))
                    return .ok(.bool(true))
                },
                // Override built-in nux/app::open_link to confirm developer handlers win over built-ins.
                NuxExternKey(library: "nux/app", name: "open_link"): { _ in
                    return .ok(.bool(false))
                },
            ],
            sourceHandlers: [
                NuxExternKey(library: "acme/account", name: "current_tier"): { _ in
                    return .ok(.string("pro"))
                },
                // Local (nil, "current_tier") must NOT collide with another library!
                NuxExternKey(library: nil, name: "current_tier"): { _ in
                    return .ok(.string("local"))
                },
            ],
            app: app,
            store: store
        )

        // 1. Developer handler for ("nux/app", "open_link") takes priority over NuxAppAdapter.
        let customOpen = await router.route(
            NuxExternCall(library: "nux/app", name: "open_link", awaited: true, arguments: ["url": .string("https://example.com")]),
            allowsHostExterns: true
        )
        XCTAssertEqual(customOpen, .ok(.bool(false)))
        XCTAssertTrue(openedURLs.get().isEmpty)

        // 2. Non-overridden nux/app calls still route to NuxAppAdapter with exact ordered fields.
        let notif = await router.route(
            NuxExternCall(library: "nux/app", name: "notificationStatus", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(notif, .fields([.string("prompt"), .bool(true)]))

        let reqNotif = await router.route(
            NuxExternCall(
                library: "nux/app",
                name: "requestNotificationPermission",
                awaited: true,
                arguments: ["provisional": .bool(true)]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(reqNotif, .fields([.string("granted"), .bool(false)]))
        XCTAssertEqual(provisionalBox.get(), true)

        let att = await router.route(
            NuxExternCall(library: "nux/app", name: "trackingStatus", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(att, .fields([.string("denied"), .bool(false)]))

        let openSettings = await router.route(
            NuxExternCall(
                library: "nux/app",
                name: "openAppSettings",
                awaited: true,
                arguments: ["section": .string("notifications")]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(openSettings, .fields([.bool(true)]))
        XCTAssertEqual(settingsSectionBox.get(), .notifications)

        let photosReply = await router.route(
            NuxExternCall(library: "nux/app", name: "requestPhotosPermission", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(photosReply, .fields([.string("limited"), .bool(false)]))

        let locReply = await router.route(
            NuxExternCall(
                library: "nux/app",
                name: "requestLocationPermission",
                awaited: true,
                arguments: ["accuracy": .string("approximate")]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(locReply, .fields([.string("when_in_use"), .string("approximate"), .bool(false)]))

        let alarmReply = await router.route(
            NuxExternCall(library: "nux/app", name: "exactAlarmStatus", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(alarmReply, .fields([.string("granted"), .bool(false)]))

        let reviewReply = await router.route(
            NuxExternCall(library: "nux/store", name: "requestReview", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(reviewReply, .fields([.string("completed")]))

        let manageSubsReply = await router.route(
            NuxExternCall(library: "nux/store", name: "manageSubscriptions", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(manageSubsReply, .fields([.string("completed")]))

        let redeemReply = await router.route(
            NuxExternCall(library: "nux/store", name: "redeemOfferCode", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(redeemReply, .fields([.string("canceled")]))

        // 3. Strict library scoping on custom handlers.
        let acmeTier = await router.route(
            NuxExternCall(library: "acme/account", name: "current_tier", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(acmeTier, .ok(.string("pro")))

        let localTier = await router.route(
            NuxExternCall(library: nil, name: "current_tier", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(localTier, .ok(.string("local")))

        let otherLibTier = await router.route(
            NuxExternCall(library: "other/account", name: "current_tier", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(
            otherLibTier,
            .failure(
                code: .refused,
                reason: "unhandled_extern",
                message: "No host handler registered for extern 'other/account::current_tier'"
            )
        )

        // 4. Built-in nux/store adapter: product, purchase ("canceled" single-l), restore, has.
        let productReply = await router.route(
            NuxExternCall(library: "nux/store", name: "product", awaited: true, arguments: ["ios": .string("com.acme.pro")]),
            allowsHostExterns: true
        )
        guard case .fields(let fields) = productReply else {
            return XCTFail("Expected .fields for product, got \(productReply)")
        }
        XCTAssertEqual(fields.count, 12)
        XCTAssertEqual(fields[0], .string("com.acme.pro"))
        XCTAssertEqual(fields[2], .string("$9.99"))

        let purchaseReply = await router.route(
            NuxExternCall(
                library: "nux/store",
                name: "purchase",
                awaited: true,
                arguments: ["product": .record(["id": .string("com.acme.pro")])]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(purchaseReply, .fields([.string("canceled")]))

        let restoreReply = await router.route(
            NuxExternCall(library: "nux/store", name: "restore", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(restoreReply, .fields([.string("completed")]))

        let hasReply = await router.route(
            NuxExternCall(library: "nux/store", name: "has", awaited: true, arguments: ["ios": .string("com.acme.pro")]),
            allowsHostExterns: true
        )
        XCTAssertEqual(hasReply, .ok(.bool(false)))

        // 5. allowsHostExterns == false refuses EVERY client extern fail-closed!
        let blockedCustom = await router.route(
            NuxExternCall(library: nil, name: "save_onboarding", awaited: false, arguments: ["step": .number(2)]),
            allowsHostExterns: false
        )
        XCTAssertEqual(
            blockedCustom,
            .failure(
                code: .refused,
                reason: "untrusted_feature",
                message: "Host extern calls are disabled by trust policy"
            )
        )

        let blockedStore = await router.route(
            NuxExternCall(library: "nux/store", name: "restore", awaited: true),
            allowsHostExterns: false
        )
        XCTAssertEqual(
            blockedStore,
            .failure(
                code: .refused,
                reason: "untrusted_feature",
                message: "Host extern calls are disabled by trust policy"
            )
        )
    }

    func testExternRouterMapsThrownErrorsAndInvalidLinkURLs() async {
        let app = NuxDefaultAppAdapter(openLink: { _ in true })
        let offlineStore = MockStoreDelegate(productError: NuxStoreError.offline)
        let router = NuxExternRouter(
            sendHandlers: [
                NuxExternKey(library: nil, name: "fail_offline"): { _ in
                    throw NuxError.offline("airplane mode")
                },
                NuxExternKey(library: nil, name: "fail_timeout"): { _ in
                    throw URLError(.timedOut)
                },
            ],
            app: app,
            store: offlineStore
        )

        let jsLink = await router.route(
            NuxExternCall(library: "nux/app", name: "open_link", awaited: true, arguments: ["url": .string("javascript:alert(1)")]),
            allowsHostExterns: true
        )
        XCTAssertEqual(jsLink, .failure(code: .refused, reason: "invalid-url", message: "The link URL is invalid."))

        let storeOffline = await router.route(
            NuxExternCall(library: "nux/store", name: "product", awaited: true, arguments: ["ios": .string("com.acme.pro")]),
            allowsHostExterns: true
        )
        XCTAssertEqual(storeOffline, .failure(code: .offline, reason: "offline", message: "You're offline."))

        let handlerOffline = await router.route(
            NuxExternCall(library: nil, name: "fail_offline", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(handlerOffline, .failure(code: .offline, reason: "offline", message: "airplane mode"))

        let handlerTimeout = await router.route(
            NuxExternCall(library: nil, name: "fail_timeout", awaited: true),
            allowsHostExterns: true
        )
        if case .failure(let code, let reason, _) = handlerTimeout {
            XCTAssertEqual(code, .timeout)
            XCTAssertEqual(reason, "timeout")
        } else {
            XCTFail("Expected timeout failure, got \(handlerTimeout)")
        }
    }

    // MARK: - Start Event Auto-Selection

    func testResolveStartEventRules() throws {
        XCTAssertEqual(
            try NuxSession.resolveStartEvent(explicit: "custom_start", declaredClientEvents: ["a", "b"]),
            "custom_start"
        )
        XCTAssertEqual(
            try NuxSession.resolveStartEvent(explicit: nil, declaredClientEvents: ["started"]),
            "started"
        )
        XCTAssertEqual(
            try NuxSession.resolveStartEvent(explicit: nil, declaredClientEvents: ["$navigate", "$app_opened"]),
            "$app_opened"
        )
        XCTAssertEqual(
            try NuxSession.resolveStartEvent(explicit: nil, declaredClientEvents: ["other", "app_opened"]),
            "app_opened"
        )
        XCTAssertThrowsError(try NuxSession.resolveStartEvent(explicit: nil, declaredClientEvents: [])) { error in
            guard case NuxError.startFailed = error else {
                return XCTFail("Expected startFailed, got \(error)")
            }
        }
        XCTAssertThrowsError(try NuxSession.resolveStartEvent(explicit: nil, declaredClientEvents: ["a", "b"])) { error in
            guard case NuxError.startFailed = error else {
                return XCTFail("Expected startFailed for ambiguous starts, got \(error)")
            }
        }
    }

    func testCheckpointWriterDeduplicatesUnchangedWritesAndRemovesOnDismiss() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-cp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("state.bin")
        let writer = NuxCheckpointWriter(url: fileURL)

        let payload1 = Data("checkpoint-v1".utf8)
        XCTAssertTrue(writer.write(payload1))
        XCTAssertEqual(try Data(contentsOf: fileURL), payload1)

        // Overwrite externally and confirm unchanged write is a no-op (proves deduplication).
        let sentinel = Data("sentinel-external".utf8)
        try sentinel.write(to: fileURL)
        XCTAssertTrue(writer.write(payload1))
        XCTAssertEqual(try Data(contentsOf: fileURL), sentinel)

        // New bytes write atomically.
        let payload2 = Data("checkpoint-v2".utf8)
        XCTAssertTrue(writer.write(payload2))
        XCTAssertEqual(try Data(contentsOf: fileURL), payload2)

        // retireAndRemove clears disk file and permanently rejects subsequent writes.
        writer.retireAndRemove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(writer.write(payload2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }
    func testManifestParsesRequiredCapabilitiesAndPermissionsProviderDegradesSafely() async throws {
        let json = """
        {
          "schema": "nux.bundle.v2",
          "program": {
            "key": "blobs/plan.bin",
            "sha256": "\(String(repeating: "a", count: 64))",
            "sizeBytes": 128
          },
          "assets": [],
          "capabilities": {
            "libraries": ["nux/app", "nux/store"],
            "requiredCapabilities": ["nux/app.camera", "nux/store.purchase"]
          }
        }
        """
        let manifest = try NuxBundleManifest.parse(from: Data(json.utf8))
        XCTAssertEqual(manifest.capabilities?.requiredCapabilities, ["nux/app.camera", "nux/store.purchase"])

        // Verify optional NuxSystemPermissionsProvider and ATT degrade safely to `.unknown`
        // (with `canPrompt == false`) whenever Info.plist usage descriptions are absent.
        let provider = NuxSystemPermissionsProvider(infoPlistLookup: { _ in nil })
        let camStatus = await provider.cameraStatus()
        let camRequested = await provider.requestCameraPermission()
        let photoStatus = await provider.photosStatus()
        let photoRequested = await provider.requestPhotosPermission()
        let localNetStatus = await provider.localNetworkStatus()
        let localNetRequested = await provider.requestLocalNetworkPermission()
        let defaultAdapter = NuxDefaultAppAdapter(infoPlistLookup: { _ in nil })
        let trackingStatus = await defaultAdapter.trackingStatus()
        let trackingRequested = await defaultAdapter.requestTrackingPermission()

        XCTAssertEqual(camStatus, .unknown)
        XCTAssertEqual(camRequested, .unknown)
        XCTAssertEqual(photoStatus, .unknown)
        XCTAssertEqual(photoRequested, .unknown)
        XCTAssertEqual(localNetStatus, .unknown)
        XCTAssertEqual(localNetRequested, .unknown)
        XCTAssertEqual(trackingStatus, .unknown)
        XCTAssertEqual(trackingRequested, .unknown)

        // Verify legacy PRMP 33 plans (even with a capabilities object) and pre-Phase-2A PRMP 35 plans
        // stay on the 1-field PermissionStatus shape, while Phase-2A PRMP 35 plans enable can_prompt.
        var prmp33Bytes = Data([0x50, 0x52, 0x4D, 0x50, 33, 0])
        prmp33Bytes.append(Data("state".utf8))
        XCTAssertFalse(
            NuxBundleManifest.planIncludesPermissionCanPrompt(planBytes: prmp33Bytes, manifest: manifest)
        )
        var prmp35LegacyBytes = Data([0x50, 0x52, 0x4D, 0x50, 35, 0])
        prmp35LegacyBytes.append(Data("state".utf8))
        XCTAssertFalse(
            NuxBundleManifest.planIncludesPermissionCanPrompt(planBytes: prmp35LegacyBytes, manifest: manifest)
        )
        var prmp35ExpandedBytes = Data([0x50, 0x52, 0x4D, 0x50, 35, 0])
        prmp35ExpandedBytes.append(Data("can_prompt".utf8))
        XCTAssertTrue(
            NuxBundleManifest.planIncludesPermissionCanPrompt(planBytes: prmp35ExpandedBytes, manifest: manifest)
        )
        var prmp36ExpandedBytes = Data([0x50, 0x52, 0x4D, 0x50, 36, 0])
        prmp36ExpandedBytes.append(Data("can_prompt".utf8))
        XCTAssertTrue(
            NuxBundleManifest.planIncludesPermissionCanPrompt(planBytes: prmp36ExpandedBytes, manifest: manifest)
        )
    }

    // MARK: - Phase 3C: Health, Auth, System & ScreenTime Adapters

    func testExternRouterRoutesPhase3HealthAuthAndSystemCalls() async {
        let router = NuxExternRouter(
            health: MockHealthAdapter(),
            auth: MockAuthAdapter(),
            system: MockSystemAdapter()
        )

        let avail = await router.route(
            NuxExternCall(library: "nux/health", name: "healthAvailability", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(avail, .fields([.string("available"), .string("healthkit")]))

        let healthAccess = await router.route(
            NuxExternCall(
                library: "nux/health",
                name: "requestHealthAccess",
                awaited: false,
                arguments: [
                    "read": .list([.string("steps"), .string("sleep")]),
                    "write": .list([.string("workouts")]),
                ]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(
            healthAccess,
            .fields([.string("completed"), .null, .list([.string("workouts")])])
        )

        let bioCap = await router.route(
            NuxExternCall(library: "nux/auth", name: "biometricCapability", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(bioCap, .fields([.string("face_id"), .bool(true)]))

        let apple = await router.route(
            NuxExternCall(
                library: "nux/auth",
                name: "signInWithApple",
                awaited: false,
                arguments: ["scopes": .list([.string("email"), .string("full_name")])]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(
            apple,
            .fields([
                .string("completed"),
                .string("apple"),
                .string("tok_apple"),
                .string("alex@example.com"),
                .string("Alex Rivera"),
            ])
        )

        let webAuth = await router.route(
            NuxExternCall(
                library: "nux/auth",
                name: "authenticateWeb",
                awaited: false,
                arguments: [
                    "url": .string("https://auth.example.com/authorize"),
                    "callback_scheme": .string("myapp"),
                    "ephemeral": .bool(true),
                ]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(webAuth, .fields([.string("completed"), .string("myapp://callback?code=ok")]))

        let badWebAuth = await router.route(
            NuxExternCall(
                library: "nux/auth",
                name: "authenticateWeb",
                awaited: false,
                arguments: [
                    "url": .string("javascript:alert(1)"),
                    "callback_scheme": .string("myapp"),
                ]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(badWebAuth, .fields([.string("failed"), .null]))

        let bio = await router.route(
            NuxExternCall(
                library: "nux/auth",
                name: "authenticateBiometric",
                awaited: false,
                arguments: ["reason": .string("Unlock vault"), "allow_passcode": .bool(true)]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(bio, .fields([.string("authenticated")]))

        let share = await router.route(
            NuxExternCall(
                library: "nux/system",
                name: "share",
                awaited: false,
                arguments: ["text": .string("Hello"), "url": .string("https://nuxie.io")]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(share, .fields([.string("shared"), .string("com.apple.UIKit.activity.Message")]))

        let media = await router.route(
            NuxExternCall(
                library: "nux/system",
                name: "pickMedia",
                awaited: false,
                arguments: ["kind": .string("images"), "limit": .number(2)]
            ),
            allowsHostExterns: true
        )
        XCTAssertEqual(
            media,
            .fields([
                .string("selected"),
                .list([
                    .record([
                        "uri": .string("file:///tmp/photo.jpg"),
                        "kind": .string("image"),
                        "width": .number(1200),
                        "height": .number(1600),
                    ])
                ]),
            ])
        )

        let contact = await router.route(
            NuxExternCall(library: "nux/system", name: "pickContact", awaited: false),
            allowsHostExterns: true
        )
        XCTAssertEqual(
            contact,
            .fields([
                .string("selected"),
                .string("Alex Rivera"),
                .string("alex@example.com"),
                .string("+15550148920"),
            ])
        )
    }

    func testHealthKitAdapterAndScreenTimeProviderSafelyGuardMissingKeysAndForwardPermissions() async {
        let missingKeys = NuxHealthKitAdapter(infoPlistLookup: { _ in nil })
        let res = await missingKeys.requestHealthAccess(read: [.steps], write: [.workouts])
        XCTAssertEqual(res, .unavailable)

        let unavailableDefault = NuxUnavailableHealthAdapter()
        let avail = await unavailableDefault.healthAvailability()
        XCTAssertEqual(avail, .unavailable)

        #if os(iOS) && !targetEnvironment(macCatalyst)
        // Every canonical NuxHealthDataType (all 30) maps to at least one readable HealthKit type;
        // `.exerciseTime` is read-only in HealthKit and must NOT be passed to `toShare`.
        XCTAssertEqual(NuxHealthDataType.allCases.count, 30)
        for dataType in NuxHealthDataType.allCases {
            XCTAssertFalse(
                NuxHealthKitAdapter.readObjectTypes(for: dataType).isEmpty,
                "Missing HealthKit read mapping for \(dataType.rawValue)"
            )
            if dataType == .exerciseTime {
                XCTAssertTrue(
                    NuxHealthKitAdapter.shareSampleTypes(for: dataType).isEmpty,
                    ".exerciseTime must be excluded from HealthKit write/share requests"
                )
            } else {
                XCTAssertFalse(
                    NuxHealthKitAdapter.shareSampleTypes(for: dataType).isEmpty,
                    "Missing HealthKit write mapping for \(dataType.rawValue)"
                )
            }
        }
        #endif

        // NuxFamilyControlsPermissionsProvider forwards non-ScreenTime calls to its wrapped provider.
        let familyControlsWrapper = NuxFamilyControlsPermissionsProvider(wrapping: MockPermissionsProvider())
        let photos = await familyControlsWrapper.requestPhotosPermission()
        XCTAssertEqual(photos, .limited)

        // Base64URL WebAuthn challenge decoding accepts unpadded Base64URL and rejects garbage.
        XCTAssertEqual(
            NuxDefaultAuthAdapter.decodeWebAuthnChallenge("AQID_-8"),
            Data([0x01, 0x02, 0x03, 0xFF, 0xEF])
        )
        XCTAssertNil(NuxDefaultAuthAdapter.decodeWebAuthnChallenge("not!valid*base64"))
        XCTAssertNil(NuxDefaultAuthAdapter.decodeWebAuthnChallenge(""))
        XCTAssertNil(NuxDefaultAuthAdapter.decodeWebAuthnChallenge(nil))

        // Face ID usage description lookup helper rejects missing/blank values.
        let noFaceIDKey = NuxDefaultAuthAdapter(infoPlistLookup: { _ in nil })
        XCTAssertFalse(noFaceIDKey.hasFaceIDUsageDescription())
        let withFaceIDKey = NuxDefaultAuthAdapter(infoPlistLookup: { $0 == "NSFaceIDUsageDescription" ? "Unlock" : nil })
        XCTAssertTrue(withFaceIDKey.hasFaceIDUsageDescription())

        // Huge finite media selection limit must clamp cleanly without trapping.
        let limitRouter = NuxExternRouter(system: MockSystemAdapter())
        let clampedMedia = await limitRouter.route(
            NuxExternCall(
                library: "nux/system",
                name: "pickMedia",
                awaited: false,
                arguments: ["kind": .string("images"), "limit": .number(1e20)]
            ),
            allowsHostExterns: true
        )
        if case .fields(let fields) = clampedMedia {
            XCTAssertEqual(fields.first, .string("selected"))
        } else {
            XCTFail("Expected clamped pickMedia result, got \(clampedMedia)")
        }

        // Four-arg router update must preserve existing health/auth/system adapters.
        let preservedRouter = NuxExternRouter(
            health: MockHealthAdapter(),
            auth: MockAuthAdapter(),
            system: MockSystemAdapter()
        )
        preservedRouter.update(sendHandlers: [:], sourceHandlers: [:], app: nil, store: nil)
        let preservedHealth = await preservedRouter.route(
            NuxExternCall(library: "nux/health", name: "healthAvailability", awaited: true),
            allowsHostExterns: true
        )
        XCTAssertEqual(preservedHealth, .fields([.string("available"), .string("healthkit")]))
    }
}

private struct MockHealthAdapter: NuxHealthAdapter {
    func healthAvailability() async -> NuxHealthAvailability {
        NuxHealthAvailability(state: .available, platformProvider: .healthkit)
    }

    func requestHealthAccess(
        read: [NuxHealthDataType],
        write: [NuxHealthDataType]
    ) async -> NuxHealthAccessResult {
        NuxHealthAccessResult(status: .completed, readGranted: nil, writeGranted: write)
    }
}

private struct MockAuthAdapter: NuxAuthAdapter {
    func biometricCapability() async -> NuxBiometricCapability {
        NuxBiometricCapability(kind: .faceID, available: true)
    }

    func signInWithApple(scopes: [NuxAuthScope]) async -> NuxAuthCredential {
        NuxAuthCredential(
            status: .completed,
            provider: .apple,
            token: "tok_apple",
            email: scopes.contains(.email) ? "alex@example.com" : nil,
            displayName: scopes.contains(.fullName) ? "Alex Rivera" : nil
        )
    }

    func signInWithGoogle(autoSelect: Bool) async -> NuxAuthCredential {
        NuxAuthCredential(status: .completed, provider: .google, token: "tok_google")
    }

    func authenticatePasskey(challenge: String?) async -> NuxAuthCredential {
        NuxAuthCredential(status: .completed, provider: .passkey, token: "tok_passkey")
    }

    func authenticateWeb(url: URL, callbackScheme: String, ephemeral: Bool) async -> NuxWebAuthResult {
        NuxWebAuthResult(status: .completed, callbackURL: "\(callbackScheme)://callback?code=ok")
    }

    func authenticateBiometric(reason: String, allowPasscode: Bool) async -> NuxBiometricStatus {
        .authenticated
    }
}

private struct MockSystemAdapter: NuxSystemAdapter {
    func share(text: String?, url: URL?, title: String?) async -> NuxShareResult {
        NuxShareResult(status: .shared, activity: "com.apple.UIKit.activity.Message")
    }

    func pickMedia(kind: NuxMediaPickKind, limit: Int) async -> NuxMediaPickResult {
        NuxMediaPickResult(
            status: .selected,
            items: [
                NuxPickedMediaItem(
                    uri: "file:///tmp/photo.jpg",
                    kind: .image,
                    width: 1200,
                    height: 1600
                )
            ]
        )
    }

    func pickContact() async -> NuxContactPickResult {
        NuxContactPickResult(
            status: .selected,
            displayName: "Alex Rivera",
            email: "alex@example.com",
            phone: "+15550148920"
        )
    }
}

private struct MockPermissionsProvider: NuxPermissionsProvider {
    func requestPhotosPermission() async -> NuxLimitedPermissionStatus {
        .limited
    }

    func requestLocationPermission(accuracy: NuxLocationAccuracy?) async -> NuxLocationPermissionStatus {
        NuxLocationPermissionStatus(
            state: .whenInUse,
            accuracy: accuracy ?? .precise,
            canPrompt: false
        )
    }
}

private struct MockStoreDelegate: NuxStoreDelegate {
    var products: [String: NuxStoreProduct] = [:]
    var productError: Error? = nil
    var purchaseResult: NuxStorePurchaseStatus = .completed
    var restoreResult: NuxStorePurchaseStatus = .completed
    var reviewResult: NuxStoreReviewOutcome = .completed
    var manageSubscriptionsResult: NuxStoreSheetOutcome = .completed
    var redeemOfferCodeResult: NuxStoreSheetOutcome = .canceled

    func product(id: String) async throws -> NuxStoreProduct? {
        if let productError { throw productError }
        return products[id]
    }

    func purchase(productId: String) async -> NuxStorePurchaseStatus {
        purchaseResult
    }

    func restore() async -> NuxStorePurchaseStatus {
        restoreResult
    }

    func requestReview() async -> NuxStoreReviewOutcome {
        reviewResult
    }

    func manageSubscriptions(productId: String?) async -> NuxStoreSheetOutcome {
        manageSubscriptionsResult
    }

    func redeemOfferCode() async -> NuxStoreSheetOutcome {
        redeemOfferCodeResult
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&value)
        lock.unlock()
    }
}
