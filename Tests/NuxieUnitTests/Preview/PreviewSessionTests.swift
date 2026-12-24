import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

final class PreviewSessionTests: XCTestCase {
    private var tempDir: URL!
    private var urlSession: URLSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PreviewSessionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [PreviewMockURLProtocol.self]
        urlSession = URLSession(configuration: sessionConfig)
        PreviewMockURLProtocol.reset()
    }

    override func tearDown() async throws {
        await NuxieSDK.shared.shutdown()
        PreviewMockURLProtocol.reset()
        urlSession?.invalidateAndCancel()
        urlSession = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    // MARK: - 1. pk_draft_ Staging Channel Key & Cache Isolation

    func testPublishableKeyModesDoNotConflateStagingWithLegacyTest() {
        XCTAssertEqual(NuxieRuntimeMode.forPublishableKey("pk_live_abc123"), .production)
        XCTAssertEqual(NuxieRuntimeMode.forPublishableKey("pk_draft_staging_1"), .staging)
        XCTAssertEqual(NuxieRuntimeMode.forPublishableKey("pk_test_legacy_1"), .legacyTest)
        XCTAssertEqual(NuxieConfiguration(apiKey: "pk_draft_staging_1").channelMode, .staging)

        // PurchaseStorageScope keeps Staging distinct from legacy Test and Production on disk,
        // while keeping the server-pinned appAccountToken environment aligned.
        let prodScope = PurchaseStorageScope(appIdentifier: "com.nuxie.app", apiKey: "pk_live_1", testStoreEnabled: false)
        let stagingScopeA = PurchaseStorageScope(appIdentifier: "com.nuxie.app", apiKey: "pk_draft_a", testStoreEnabled: false)
        let stagingScopeB = PurchaseStorageScope(appIdentifier: "com.nuxie.app", apiKey: "pk_draft_b", testStoreEnabled: false)
        let testScope = PurchaseStorageScope(appIdentifier: "com.nuxie.app", apiKey: "pk_test_1", testStoreEnabled: false)

        XCTAssertNotEqual(stagingScopeA.storageDirectory(customStoragePath: tempDir), prodScope.storageDirectory(customStoragePath: tempDir))
        XCTAssertNotEqual(stagingScopeA.storageDirectory(customStoragePath: tempDir), testScope.storageDirectory(customStoragePath: tempDir))
        XCTAssertNotEqual(stagingScopeA.storageDirectory(customStoragePath: tempDir), stagingScopeB.storageDirectory(customStoragePath: tempDir))
        XCTAssertEqual(stagingScopeA.environment, "development")
        XCTAssertFalse(stagingScopeA.isLiveKey)
    }

    func testStagingDraftKeyAcceptedAndRejectsLegacyTestStore() async throws {
        // Staging key (`pk_draft_`) must NOT be accepted for legacy Test Store.
        let invalidTestStoreConfig = makeConfig(apiKey: "pk_draft_staging_key")
        invalidTestStoreConfig.testStoreEnabled = true
        XCTAssertThrowsError(try NuxieSDK.shared.setup(with: invalidTestStoreConfig))
        XCTAssertFalse(NuxieSDK.shared.isSetup)

        // Valid Staging key (`pk_draft_`) configures cleanly and stays isolated from `pk_live_`.
        PreviewMockURLProtocol.setHandler { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            if request.url?.path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let isLive = auth == "Bearer pk_live_prod_key"
                let accessJSON = isLive
                    ? #"{"prod_feature":{"ends":null,"changed":"2026-01-01T00:00:00Z"}}"#
                    : #"{"staging_feature":{"ends":null,"changed":"2026-01-01T00:00:00Z"}}"#
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":\(accessJSON),"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // 1. Seed Production (`pk_live_`) cache.
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_prod_key"))
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        let prodAccess = try await NuxieSDK.shared.hasFeature("prod_feature")
        XCTAssertTrue(prodAccess.allowed)
        await NuxieSDK.shared.shutdown()

        // 2. Switch to Staging (`pk_draft_`) over the SAME customStoragePath -> ZERO Production cache leakage!
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_draft_staging_key"))
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .staging)
        let prodVisibleInStaging = await MainActor.run { NuxieSDK.shared.features.isAllowed("prod_feature") }
        XCTAssertFalse(prodVisibleInStaging, "Staging channel must never hydrate Production cached facts")
        let stagingAccess = try await NuxieSDK.shared.hasFeature("staging_feature")
        XCTAssertTrue(stagingAccess.allowed)
        await NuxieSDK.shared.shutdown()

        // 3. Switch back to Production (`pk_live_`) -> Production cache is intact and uncontaminated!
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_prod_key"))
        let (prodState, prodStillAllowed, stagingLeaked) = await MainActor.run {
            (
                NuxieSDK.shared.features.state,
                NuxieSDK.shared.features.isAllowed("prod_feature"),
                NuxieSDK.shared.features.isAllowed("staging_feature")
            )
        }
        XCTAssertEqual(prodState, .ready)
        XCTAssertTrue(prodStillAllowed)
        XCTAssertFalse(stagingLeaked, "Staging cached facts must never bleed into Production")
    }

    // MARK: - 2. Deep Link / Universal Link Parsing & Unicode Device Name Sanitization

    func testPreviewURLParserHandlesMintedDeepLinksUniversalLinksAndRejectsUnsafeInputs() throws {
        // Backend minted custom scheme formats (`app-preview-session-service.ts`).
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "nuxie-preview://nuxie-preview?token=boot_tok_abc123")!),
            "boot_tok_abc123"
        )
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "myapp://nuxie-preview?token=boot_tok_xyz_99")!),
            "boot_tok_xyz_99"
        )
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "myapp://preview?bootstrap_token=boot_tok_456")!),
            "boot_tok_456"
        )
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "nuxie-preview://?token=boot_tok_bare")!),
            "boot_tok_bare"
        )

        // Universal Links + local dev loopback.
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "https://preview.nuxie.ai/preview?token=ul_tok_789")!),
            "ul_tok_789"
        )
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "https://app.example.com/nuxie-preview?token=ul_tok_custom")!),
            "ul_tok_custom"
        )
        XCTAssertEqual(
            PreviewURLParser.extractBootstrapToken(from: URL(string: "http://localhost:3000/preview?token=local_dev_tok")!),
            "local_dev_tok"
        )

        // Pasting full URL into dev-menu token validator works seamlessly.
        XCTAssertEqual(
            PreviewURLParser.validateBootstrapToken("  myapp://nuxie-preview?token=pasted_tok_1  "),
            "pasted_tok_1"
        )

        // Rejects unsafe schemes, non-loopback http, Web2App claim links, empty/oversized tokens.
        XCTAssertNil(PreviewURLParser.extractBootstrapToken(from: URL(string: "javascript://nuxie-preview?token=bad")!))
        XCTAssertNil(PreviewURLParser.extractBootstrapToken(from: URL(string: "http://evil.example.com/preview?token=bad")!))
        XCTAssertNil(PreviewURLParser.extractBootstrapToken(from: URL(string: "https://link.nuxie.app/r/claim_token_1234567890")!))
        XCTAssertNil(PreviewURLParser.extractBootstrapToken(from: URL(string: "myapp://nuxie-preview?token=")!))
        XCTAssertNil(PreviewURLParser.validateBootstrapToken(String(repeating: "a", count: 513)))
        XCTAssertNil(PreviewURLParser.validateBootstrapToken("tok\u{0}bad"))
    }

    func testDeviceNameSanitizationMatchesRustScalarContract() {
        XCTAssertNil(PreviewDeviceName.sanitize(nil))
        XCTAssertNil(PreviewDeviceName.sanitize("   \0\n\t  "))
        XCTAssertEqual(
            PreviewDeviceName.sanitize("  Levi's\tiPhone\n16 Pro  "),
            "Levi's iPhone 16 Pro"
        )
        // 100 ASCII chars -> truncated to exactly 64 scalar values.
        XCTAssertEqual(
            PreviewDeviceName.sanitize(String(repeating: "a", count: 100)),
            String(repeating: "a", count: 64)
        )
        // 33 emojis = 33 Unicode scalars = 66 UTF-16 code units -> must NOT be truncated!
        let thirtyThreeEmojis = String(repeating: "📱", count: 33)
        XCTAssertEqual(thirtyThreeEmojis.utf16.count, 66)
        XCTAssertEqual(PreviewDeviceName.sanitize(thirtyThreeEmojis), thirtyThreeEmojis)

        // 70 emojis -> truncated cleanly to exactly 64 Unicode scalar values without splitting surrogates!
        let seventyEmojis = String(repeating: "📱", count: 70)
        let sanitizedEmojis = PreviewDeviceName.sanitize(seventyEmojis)
        XCTAssertEqual(sanitizedEmojis?.unicodeScalars.count, 64)
        XCTAssertEqual(sanitizedEmojis, String(repeating: "📱", count: 64))
    }

    // MARK: - 3. Redeem, Header Injection, 403 Override Disabled & Reset

    func testRedeemSendsSanitizedDeviceNameAndInjectsPreviewHeaderOnAllSubsequentRequests() async throws {
        let recorded = PreviewRequestRecorder()
        let longEmojiName = "  QA\t" + String(repeating: "🚀", count: 80) + "\n"
        let expectedSanitized = PreviewDeviceName.sanitize(longEmojiName)!
        XCTAssertEqual(expectedSanitized.unicodeScalars.count, 64)

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/preview/redeem":
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pk_live_app")
                let body = Self.readBodyJSON(request)
                XCTAssertEqual(body["key"] as? String, "pk_live_app")
                XCTAssertEqual(body["bootstrap_token"] as? String, "boot_valid_123")
                XCTAssertEqual(body["device_name"] as? String, expectedSanitized)
                let payload = """
                {
                  "session_token": "ps_tok_secret_1",
                  "session_id": "ps_sess_1",
                  "draft_id": "drf_1",
                  "draft_name": "Paywall Redesign",
                  "draft_slug": "paywall-redesign",
                  "target_release_id": null,
                  "pin_mode": "follow_head",
                  "build_id": "bld_1",
                  "state_generation": 1,
                  "clock_offset_secs": 0,
                  "expires_at": "2099-01-01T00:00:00Z",
                  "initial_experience_id": null,
                  "last_pushed_experience_id": null,
                  "push_seq": 0,
                  "device_name": "\(expectedSanitized)"
                }
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            case "/v1/sync":
                let personId = Self.requestPersonId(request)
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":{"draft_pro":{"ends":null,"changed":"2026-01-01T00:00:00Z"}},"assignments":{}},"push_seq":0,"last_pushed_experience_id":null,"initial_experience_id":null,"preview_command":null}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            case "/v1/preview/heartbeat":
                let payload = """
                {"session_id":"ps_sess_1","status":"active","draft_id":"drf_1","target_release_id":null,"pin_mode":"follow_head","state_generation":1,"clock_offset_secs":0,"device_name":"\(expectedSanitized)","expires_at":"2099-01-01T00:00:00Z","push_seq":0,"last_pushed_experience_id":null,"initial_experience_id":null,"preview_command":null}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            case "/v1/events":
                let payload = #"{"accepted":1,"simulated":true,"now":"2026-01-01T00:00:00Z"}"#
                return (Self.httpResponse(request.url!, status: 202), Data(payload.utf8))

            case "/v1/preview/reset":
                let body = Self.readBodyJSON(request)
                XCTAssertEqual(body["reset_clock"] as? Bool, true)
                let payload = """
                {"session_id":"ps_sess_1","state_generation":2,"namespace":"ps:ps_sess_1_g2","clock_offset_secs":0,"build_id":"bld_2","push_seq":0,"last_pushed_experience_id":null,"expires_at":"2099-01-01T00:00:00Z"}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            default:
                return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
            }
        }

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_app"))
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)

        let deepLink = URL(string: "myapp://nuxie-preview?token=boot_valid_123")!
        XCTAssertTrue(NuxieSDK.shared.canHandlePreviewURL(deepLink))
        let maybeSession = try await NuxieSDK.shared.handlePreviewURL(deepLink, deviceName: longEmojiName)
        let session = try XCTUnwrap(maybeSession)
        XCTAssertEqual(session.sessionId, "ps_sess_1")
        XCTAssertEqual(session.targetKind, .draft)
        XCTAssertEqual(session.badgeTitle, "Draft · Paywall Redesign")
        XCTAssertEqual(session.namespace, "ps:ps_sess_1_g1")
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .previewSession)

        // Trigger sync, events, heartbeat, and reset -> ALL must carry X-Nuxie-Preview-Session!
        let draftPro = try await NuxieSDK.shared.hasFeature("draft_pro")
        XCTAssertTrue(draftPro.allowed)
        NuxieSDK.shared.trigger("preview_button_tapped")
        _ = try await NuxieSDK.shared.flushEventsForTesting()
        _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
        let resetInfo = try await NuxieSDK.shared.resetPreviewSession(resetClock: true)
        XCTAssertEqual(resetInfo.stateGeneration, 2)
        XCTAssertEqual(resetInfo.namespace, "ps:ps_sess_1_g2")

        let postRedeemRequests = recorded.requests.filter { $0.url?.path != "/v1/preview/redeem" }
        XCTAssertFalse(postRedeemRequests.isEmpty)
        for req in postRedeemRequests {
            XCTAssertEqual(
                req.value(forHTTPHeaderField: "X-Nuxie-Preview-Session"),
                "ps_tok_secret_1",
                "Expected X-Nuxie-Preview-Session on \(req.url?.path ?? "")"
            )
        }
    }

    func testRedeem403PreviewOverrideDisabledFailsCleanlyWithoutEnteringPreviewMode() async throws {
        PreviewMockURLProtocol.setHandler { request in
            if request.url?.path == "/v1/preview/redeem" {
                let payload = #"{"error":"preview_override_disabled","message":"This channel key does not permit PreviewSession overrides."}"#
                return (Self.httpResponse(request.url!, status: 403), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_no_override"))
        do {
            _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_blocked")
            XCTFail("Expected PreviewSessionError.overrideDisabled")
        } catch let error as PreviewSessionError {
            guard case .overrideDisabled = error else {
                return XCTFail("Unexpected PreviewSessionError: \(error)")
            }
        }
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        let previewState = await MainActor.run { NuxieSDK.shared.preview.state }
        XCTAssertEqual(previewState, .inactive)
    }

    // MARK: - 4. Fail-Closed 410 preview_session_ended (Zero Silent Fallback to Production)

    func testFailClosed410BlocksProductionFallbackAcrossRestartsUntilExplicitExit() async throws {
        let recorded = PreviewRequestRecorder()
        let stateBox = LockedBoolBox() // false = active preview, true = 410 ended
        let delegate = await MainActor.run { RecordingPreviewDelegate() }

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            let previewHeader = request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session")

            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_410","session_id":"ps_410","draft_id":"drf_410","draft_name":"Q4 Offer","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }

            if previewHeader == "ps_tok_410" {
                if stateBox.value {
                    let payload = #"{"error":"preview_session_ended","reason":"draft_published"}"#
                    return (Self.httpResponse(request.url!, status: 410), Data(payload.utf8))
                }
                let personId = Self.requestPersonId(request)
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":{"draft_only":{"ends":null,"changed":"2026-01-01T00:00:00Z"}},"assignments":{}},"push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }

            // Production channel requests (no X-Nuxie-Preview-Session header).
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":{"prod_only":{"ends":null,"changed":"2026-01-01T00:00:00Z"}},"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // 1. Setup Production and cache "prod_only" = true.
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_fail_closed"))
        let prodInitial = try await NuxieSDK.shared.hasFeature("prod_only")
        XCTAssertTrue(prodInitial.allowed)

        // 2. Enter PreviewSession -> isolated from Production!
        _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_410")
        let draftAccess = try await NuxieSDK.shared.hasFeature("draft_only")
        XCTAssertTrue(draftAccess.allowed)
        let prodDuringPreview = await MainActor.run { NuxieSDK.shared.features.isAllowed("prod_only") }
        XCTAssertFalse(prodDuringPreview)

        // 3. Server ends preview session (410 draft_published).
        stateBox.value = true
        recorded.clear()

        do {
            _ = try await NuxieSDK.shared.refreshFeatures()
            XCTFail("Expected 410 previewSessionEnded")
        } catch let error as NuxieSyncApiError {
            guard case .previewSessionEnded(let reason, _) = error else {
                return XCTFail("Expected previewSessionEnded, got \(error)")
            }
            XCTAssertEqual(reason, .draftPublished)
        }

        // Verify fail-closed state & delegate notification.
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .previewSession)
        let (endedState, endedReasons, prodLeakedAfter410) = await MainActor.run {
            (
                NuxieSDK.shared.preview.state,
                delegate.endedReasons,
                NuxieSDK.shared.features.isAllowed("prod_only")
            )
        }
        XCTAssertEqual(endedState.endedReason, .draftPublished)
        XCTAssertEqual(endedReasons, [.draftPublished])
        XCTAssertFalse(prodLeakedAfter410, "410 must NEVER silently fall back to Production features")

        // 4. Subsequent SDK calls MUST fail closed locally with ZERO network calls to Production!
        recorded.clear()
        do {
            _ = try await NuxieSDK.shared.hasFeature("prod_only")
            XCTFail("hasFeature must fail closed while preview session is ended")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .sessionEnded(.draftPublished))
        }
        do {
            _ = try await NuxieSDK.shared.refreshFeatures()
            XCTFail("refreshFeatures must fail closed while preview session is ended")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .sessionEnded(.draftPublished))
        }
        do {
            _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
            XCTFail("checkPreviewHeartbeat must fail closed while preview session is ended")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .sessionEnded(.draftPublished))
        }
        XCTAssertEqual(recorded.requests.count, 0, "Zero outbound HTTP requests may leave while fail-closed ended")

        // 5. Even across app restart (shutdown + setup), SDK stays fail-closed in .ended!
        await NuxieSDK.shared.shutdown()
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_fail_closed"))
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .previewSession)
        let relaunchedState = await MainActor.run { NuxieSDK.shared.preview.state }
        XCTAssertEqual(relaunchedState.endedReason, .draftPublished)
        XCTAssertEqual(recorded.requests.count, 0, "Relaunching in fail-closed ended state must NOT hit Production")

        // 6. Explicit exitPreviewSession() cleanly clears preview state and restores untouched Production!
        await NuxieSDK.shared.exitPreviewSession()
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        let (stateAfterExit, prodRestoredAfterExit, draftClearedAfterExit) = await MainActor.run {
            (
                NuxieSDK.shared.preview.state,
                NuxieSDK.shared.features.isAllowed("prod_only"),
                NuxieSDK.shared.features.isAllowed("draft_only")
            )
        }
        XCTAssertEqual(stateAfterExit, .inactive)
        XCTAssertTrue(prodRestoredAfterExit, "Exiting preview must restore untouched Production cache")
        XCTAssertFalse(draftClearedAfterExit, "Exiting preview must wipe isolated preview state")
    }

    func testReconnectFromEndedStateRedeemsFreshPreviewSession() async throws {
        let redeemCount = LockedIntBox()
        PreviewMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/preview/redeem" {
                let n = redeemCount.increment()
                let payload = """
                {"session_token":"ps_tok_\(n)","session_id":"ps_\(n)","draft_id":null,"target_release_id":"rel_\(n)","pin_mode":"pinned","build_id":null,"state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session") == "ps_tok_1" {
                let payload = #"{"error":"preview_session_ended","reason":"release_superseded"}"#
                return (Self.httpResponse(request.url!, status: 410), Data(payload.utf8))
            }
            let payload = #"{"session_id":"ps_2","status":"active","draft_id":null,"target_release_id":"rel_2","pin_mode":"pinned","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}"#
            return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
        }

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_reconnect"))
        let first = try await NuxieSDK.shared.startPreviewSession(token: "boot_1")
        XCTAssertEqual(first.targetKind, .production)
        XCTAssertEqual(first.badgeTitle, "Production")

        // Trigger 410 release_superseded -> transitions to fail-closed .ended.
        do {
            _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
            XCTFail("Expected 410 release_superseded")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .sessionEnded(.releaseSuperseded))
        }

        // Reconnect from .ended state succeeds!
        let reconnected = try await NuxieSDK.shared.startPreviewSession(token: "boot_2")
        XCTAssertEqual(reconnected.sessionId, "ps_2")
        let activeAfterReconnect = await MainActor.run { NuxieSDK.shared.preview.state }
        XCTAssertTrue(activeAfterReconnect.isActive)
        let hb = try await NuxieSDK.shared.checkPreviewHeartbeat()
        XCTAssertEqual(hb.sessionId, "ps_2")
    }

    // MARK: - 5. W25 show_experience Push & Monotonic push_seq Deduplication

    func testW25ShowExperiencePushDeduplicatesMonotonicallyAcrossSyncHeartbeatAndHeaders() async throws {
        let runner = RecordingPreviewRunner()
        let delegate = await MainActor.run { RecordingPreviewDelegate() }
        let step = LockedIntBox()

        PreviewMockURLProtocol.setHandler { request in
            let path = request.url?.path ?? ""
            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_w25","session_id":"ps_w25","draft_id":"drf_w25","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","initial_experience_id":"exp_initial","last_pushed_experience_id":null,"push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/preview/heartbeat" {
                let s = step.value
                let pushSeq = (s == 0) ? 1 : (s == 1 ? 1 : 0) // seq=1, duplicate seq=1, regression seq=0
                let expId = (s <= 1) ? "exp_paywall_v1" : "exp_old_regressed"
                let cmdJSON = pushSeq > 0
                    ? #"{"kind":"show_experience","experience_id":"\#(expId)","push_seq":\#(pushSeq)}"#
                    : "null"
                let payload = """
                {"session_id":"ps_w25","status":"active","draft_id":"drf_w25","pin_mode":"follow_head","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":\(pushSeq),"last_pushed_experience_id":"\(expId)","initial_experience_id":"exp_initial","preview_command":\(cmdJSON)}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let s = step.value
                if s == 3 {
                    // Deliver push_seq = 2 via JSON body (Edge path).
                    let payload = """
                    {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":{},"assignments":{}},"push_seq":2,"last_pushed_experience_id":"exp_upsell_v2","preview_command":{"kind":"show_experience","experience_id":"exp_upsell_v2","push_seq":2}}
                    """
                    return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
                }
                // Deliver push_seq = 3 via origin response headers (`x-nuxie-preview-*`).
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":2,"facts":{"revision":2,"properties":{},"access":{},"assignments":{}}}
                """
                let headers = [
                    "x-nuxie-preview-push-seq": "3",
                    "x-nuxie-preview-last-experience": "exp_annual_v3",
                    "x-nuxie-preview-initial-experience": "exp_initial",
                ]
                return (Self.httpResponse(request.url!, status: 200, headers: headers), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        let config = makeConfig(apiKey: "pk_live_w25")
        config.nuxExperiences = runner
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(with: config)

        // Redeem presents initial_experience_id once (push_seq = 0).
        _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_w25")
        let afterRedeem = await runner.presentedIds()
        XCTAssertEqual(afterRedeem, ["exp_initial"])

        // Heartbeat push_seq = 1 -> presents exp_paywall_v1 once.
        step.value = 0
        _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
        let afterSeq1 = await runner.presentedIds()
        XCTAssertEqual(afterSeq1, ["exp_initial", "exp_paywall_v1"])

        // Duplicate push_seq = 1 -> ignored!
        step.value = 1
        _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
        let afterDup1 = await runner.presentedIds()
        XCTAssertEqual(afterDup1, ["exp_initial", "exp_paywall_v1"])

        // Regressed push_seq = 0 -> ignored!
        step.value = 2
        _ = try await NuxieSDK.shared.checkPreviewHeartbeat()
        let afterRegress0 = await runner.presentedIds()
        XCTAssertEqual(afterRegress0, ["exp_initial", "exp_paywall_v1"])

        // Sync JSON body push_seq = 2 -> presents exp_upsell_v2 once!
        step.value = 3
        _ = try await NuxieSDK.shared.refreshFeatures()
        let afterSync2 = await runner.presentedIds()
        XCTAssertEqual(afterSync2, ["exp_initial", "exp_paywall_v1", "exp_upsell_v2"])

        // Sync origin headers push_seq = 3 -> presents exp_annual_v3 once!
        step.value = 4
        _ = try await NuxieSDK.shared.refreshFeatures()
        let afterSync3 = await runner.presentedIds()
        XCTAssertEqual(afterSync3, ["exp_initial", "exp_paywall_v1", "exp_upsell_v2", "exp_annual_v3"])

        let (lastSeq, receivedCommands) = await MainActor.run {
            (NuxieSDK.shared.preview.lastHandledPushSeq, delegate.showCommands)
        }
        XCTAssertEqual(lastSeq, 3)
        XCTAssertEqual(receivedCommands.map(\.0), ["exp_initial", "exp_paywall_v1", "exp_upsell_v2", "exp_annual_v3"])
        XCTAssertEqual(receivedCommands.map(\.1), [0, 1, 2, 3])
    }

    func testWaitAppendsPushSeqQueryParamAndParsesPushCommandMetadata() async throws {
        let transport = PreviewTransportController()
        transport.activate(sessionToken: "ps_tok_wait", lastHandledPushSeq: 4)
        let api = NuxieSyncApi(
            apiKey: "pk_live_wait",
            baseURL: SyncEndpoints.staging,
            urlSession: urlSession,
            previewTransport: transport
        )
        let installId = UUID()

        PreviewMockURLProtocol.setHandler { request in
            let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.path, "/v1/wait")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session"), "ps_tok_wait")
            let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(params["push_seq"], "4")
            let payload = """
            {"changed":true,"push_seq":5,"last_pushed_experience_id":"exp_fast_wake","initial_experience_id":"exp_init","preview_command":{"kind":"show_experience","experience_id":"exp_fast_wake","push_seq":5}}
            """
            return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
        }

        let waitResp = try await api.wait(install: installId, revision: 7)
        XCTAssertTrue(waitResp.changed)
        XCTAssertEqual(waitResp.pushSeq, 5)
        XCTAssertEqual(waitResp.lastPushedExperienceId, "exp_fast_wake")
        XCTAssertEqual(waitResp.previewCommand?.experienceId, "exp_fast_wake")
        XCTAssertEqual(waitResp.previewCommandMetadata?.showExperienceCommand?.experienceId, "exp_fast_wake")
        XCTAssertEqual(waitResp.previewCommandMetadata?.showExperienceCommand?.pushSeq, 5)
    }

    // MARK: - 6. Simulated Purchase Routing (Zero StoreKit / PurchaseDelegate Calls)

    func testSimulatedPurchaseRoutesToPreviewEndpointWithoutTouchingStoreKit() async throws {
        let recorded = PreviewRequestRecorder()
        let nativeAdapter = TrackingNativeStoreKitAdapter()
        let recoverySources = TrackingStoreRecoverySources()
        let purchaseDelegate = TrackingPurchaseDelegate()
        let runner = CapturingServicesRunner()

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/preview/redeem":
                let payload = """
                {"session_token":"ps_tok_sim","session_id":"ps_sim","draft_id":"drf_sim","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            case "/v1/sync":
                let personId = Self.requestPersonId(request)
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"facts":{"revision":1,"properties":{},"access":{},"assignments":{}},"push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            case "/v1/preview/simulate-purchase":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session"), "ps_tok_sim")
                let body = Self.readBodyJSON(request)
                let productId = body["product_id"] as? String ?? "unknown"
                let txId = body["transaction_id"] as? String ?? "sim_tx_auto"
                let payload = """
                {
                  "now": "2026-01-01T00:00:05Z",
                  "recorded": "new",
                  "product_id": "\(productId)",
                  "transaction_id": "\(txId)",
                  "simulated": true,
                  "facts": {
                    "revision": 2,
                    "properties": {},
                    "access": {
                      "pro_simulated": { "ends": null, "changed": "2026-01-01T00:00:05Z" }
                    },
                    "assignments": {}
                  }
                }
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))

            default:
                return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
            }
        }

        let config = makeConfig(apiKey: "pk_live_sim_purchase")
        config.purchaseDelegate = purchaseDelegate
        config.nuxExperiences = runner

        var overrides = NuxieCoreOverrides()
        overrides.nativePurchaseAdapter = nativeAdapter
        overrides.transactionRecoverySources = recoverySources
        overrides.confirmSimulatedPurchase = { _ in .confirm }

        try NuxieSDK.shared.setup(with: config, overrides: overrides)
        _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_sim")

        // 1. Direct simulated purchase API grants preview facts without touching StoreKit or purchaseDelegate.
        let simResult = try await NuxieSDK.shared.simulatePreviewPurchase(
            productId: "pro_monthly_draft",
            transactionId: "sim_explicit_1"
        )
        XCTAssertTrue(simResult.simulated)
        XCTAssertEqual(simResult.productId, "pro_monthly_draft")
        XCTAssertEqual(simResult.transactionId, "sim_explicit_1")
        XCTAssertEqual(simResult.recorded, "new")

        let granted = try await NuxieSDK.shared.hasFeature("pro_simulated")
        XCTAssertTrue(granted.allowed, "Simulated purchase facts must commit into FeatureInfo immediately")

        // 2. Experience store checkout (`PrimerStoreService.purchase`) also routes through simulated
        //    purchase confirmation to `/v1/preview/simulate-purchase` and never calls StoreKit!
        let services = try await runner.waitForServices()
        let pub = makeDummyPublication()
        let status = await services.store.purchase(id: "pro_annual_draft", for: 1, from: pub)
        XCTAssertEqual(status, .completed)

        let simRequests = recorded.requests.filter { $0.url?.path == "/v1/preview/simulate-purchase" }
        XCTAssertEqual(simRequests.count, 2)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/purchase" }.count, 0)
        let nativePurchaseCount = await nativeAdapter.purchaseCallCount
        let nativeRestoreCount = await nativeAdapter.restoreCallCount
        let recoveryReadCount = await recoverySources.readCount
        XCTAssertEqual(nativePurchaseCount, 0, "Real StoreKit purchase must NEVER be called in PreviewSession")
        XCTAssertEqual(nativeRestoreCount, 0, "Real StoreKit restore must NEVER be called in PreviewSession")
        XCTAssertEqual(recoveryReadCount, 0, "StoreKit recovery must NEVER run in PreviewSession")
        XCTAssertEqual(purchaseDelegate.purchaseCalls, 0, "Host NuxiePurchaseDelegate must NEVER be called in PreviewSession")

        // 3. Simulated restore returns .restored without touching StoreKit!
        let restoreResult = await NuxieSDK.shared.restorePurchases()
        guard case .restored = restoreResult else {
            return XCTFail("Expected .restored for simulated preview restore, got \(restoreResult)")
        }
        let nativeRestoreCountAfter = await nativeAdapter.restoreCallCount
        XCTAssertEqual(nativeRestoreCountAfter, 0)
        XCTAssertEqual(purchaseDelegate.restoreCalls, 0)
    }

    func testSimulatedPurchaseCancellationAnd410Disambiguation() async throws {
        // 1. Verify NuxieSyncApi distinguishes install-deleted 410 from preview_session_ended 410.
        let api = NuxieSyncApi(
            apiKey: "pk_live_410_check",
            baseURL: SyncEndpoints.staging,
            urlSession: urlSession
        )
        let syncReq = SyncRequest(key: "pk_live_410_check", install: UUID(), personId: "u1", open: true)

        PreviewMockURLProtocol.setHandler { request in
            (Self.httpResponse(request.url!, status: 410), Data(#"{"error":"deleted"}"#.utf8))
        }
        do {
            _ = try await api.sync(syncReq)
            XCTFail("Expected .gone")
        } catch let error as NuxieSyncApiError {
            XCTAssertEqual(error, .gone(message: "deleted"))
        }

        PreviewMockURLProtocol.setHandler { request in
            (Self.httpResponse(request.url!, status: 410), Data(#"{"error":"preview_session_ended","reason":"draft_discarded"}"#.utf8))
        }
        do {
            _ = try await api.sync(syncReq)
            XCTFail("Expected .previewSessionEnded(.draftDiscarded)")
        } catch let error as NuxieSyncApiError {
            guard case .previewSessionEnded(let reason, _) = error else {
                return XCTFail("Expected previewSessionEnded, got \(error)")
            }
            XCTAssertEqual(reason, .draftDiscarded)
        }

        // 2. Verify cancelling the simulated purchase confirmation sheet hits neither server nor StoreKit.
        let recorded = PreviewRequestRecorder()
        let nativeAdapter = TrackingNativeStoreKitAdapter()
        let runner = CapturingServicesRunner()
        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            if request.url?.path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_cancel","session_id":"ps_cancel","draft_id":"drf_cancel","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        let config = makeConfig(apiKey: "pk_live_sim_cancel")
        config.nuxExperiences = runner
        var overrides = NuxieCoreOverrides()
        overrides.nativePurchaseAdapter = nativeAdapter
        overrides.confirmSimulatedPurchase = { _ in .cancelled }
        try NuxieSDK.shared.setup(with: config, overrides: overrides)
        _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_cancel")
        let services = try await runner.waitForServices()
        let status = await services.store.purchase(id: "pro_cancel", for: 1, from: makeDummyPublication())
        XCTAssertEqual(status, .cancelled)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/simulate-purchase" }.count, 0)
        let cancelPurchaseCount = await nativeAdapter.purchaseCallCount
        XCTAssertEqual(cancelPurchaseCount, 0)
    }

    // MARK: - 7. W46 Canonical Parser Parity & Runtime URL Scheme Discovery

    func testCanonicalPreviewURLParserFragmentPrecedencePlatformPathAndSecurityRejects() {
        // Fragment `#token=...` takes precedence over query `?token=...` and preserves `exp`.
        let fragPreferred = URL(string: "https://acme.nuxie.app/nuxie-preview/plat_ios_1?token=query_tok&exp=exp_q#token=frag_tok_1&exp=exp_frag_1")!
        XCTAssertEqual(
            PreviewURLParser.parse(fragPreferred),
            ParsedPreviewLink(bootstrapToken: "frag_tok_1", experienceId: "exp_frag_1")
        )

        // Custom scheme with fragment + `experience_id` alias.
        let customFrag = URL(string: "stillwater://nuxie-preview#token=boot_abc.123_~-&experience_id=exp_paywall_2")!
        XCTAssertEqual(
            PreviewURLParser.parse(customFrag),
            ParsedPreviewLink(bootstrapToken: "boot_abc.123_~-", experienceId: "exp_paywall_2")
        )

        // Loose `?nuxie_preview_token=` works on arbitrary paths; `/preview/redeem` and `/v1/preview/redeem` accepted.
        XCTAssertEqual(
            PreviewURLParser.parse(URL(string: "https://acme.example.com/some/page?nuxie_preview_token=loose_tok_1&exp=exp_1")!),
            ParsedPreviewLink(bootstrapToken: "loose_tok_1", experienceId: "exp_1")
        )
        XCTAssertEqual(
            PreviewURLParser.parse(URL(string: "https://acme.nuxie.app/preview/redeem?token=redeem_tok")!),
            ParsedPreviewLink(bootstrapToken: "redeem_tok", experienceId: nil)
        )
        XCTAssertEqual(
            PreviewURLParser.parse(URL(string: "https://acme.nuxie.app/v1/preview/redeem#token=v1_tok")!),
            ParsedPreviewLink(bootstrapToken: "v1_tok", experienceId: nil)
        )

        // Invalid `exp` is ignored rather than leaking untrusted chars, while valid token still parses.
        XCTAssertEqual(
            PreviewURLParser.parse(URL(string: "stillwater://nuxie-preview#token=valid_tok&exp=bad%20exp!")!),
            ParsedPreviewLink(bootstrapToken: "valid_tok", experienceId: nil)
        )

        // Loose route MUST require valid `nuxie_preview_token` (never fall back to generic `token` on unrelated routes).
        XCTAssertNil(PreviewURLParser.parse(URL(string: "stillwater://login?token=accountToken#nuxie_preview_token=")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "https://acme.example.com/auth?token=accountToken&nuxie_preview_token=bad%20token")!))

        // Security rejects: userinfo (`user@`), whitespace inside URL token, shell injection chars, invalid platform segment.
        XCTAssertNil(PreviewURLParser.parse(URL(string: "https://evil@acme.nuxie.app/nuxie-preview/plat_1#token=tok_1")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "stillwater://user:pass@nuxie-preview?token=tok_1")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "stillwater://nuxie-preview?token=%20tok_1%20")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "stillwater://nuxie-preview?token=tok;rm-rf")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "https://acme.nuxie.app/nuxie-preview/plat_1/extra#token=tok_1")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "intent://nuxie-preview?token=tok_1")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "android-app://nuxie-preview?token=tok_1")!))
        XCTAssertNil(PreviewURLParser.parse(URL(string: "file:///nuxie-preview?token=tok_1")!))

        // Manual input parses pasted full preview URL including `exp`.
        XCTAssertEqual(
            PreviewURLParser.parseManualInput("  https://preview.nuxie.app/nuxie-preview/plat_1#token=paste_tok&exp=exp_paste  "),
            ParsedPreviewLink(bootstrapToken: "paste_tok", experienceId: "exp_paste")
        )
    }

    func testURLSchemeCollectorScansAllEntriesFiltersOAuthAndSyncHeaderOmittedInPreview() async throws {
        let infoDict: [String: Any] = [
            "CFBundleURLTypes": [
                ["CFBundleURLSchemes": ["fb123456789", "com.googleusercontent.apps.999-abc", "Stillwater"]],
                ["CFBundleURLSchemes": ["http", "https", "nuxie-preview", "db-1234", "stillwater-qa", "stillwater"]],
                ["CFBundleURLSchemes": ["twitterkit-abc", "msauth.com.acme", "wx123", "appcenter-1", "branchio", "z-scheme", "a-scheme", "b-scheme", "c-scheme", "d-scheme", "e-scheme", "f-scheme", "g-scheme"]],
            ],
        ]
        let collected = PreviewURLSchemeCollector.collectSchemes(from: infoDict)
        XCTAssertEqual(collected.count, 8, "Detected schemes must be capped at 8")
        XCTAssertEqual(
            collected,
            ["a-scheme", "b-scheme", "c-scheme", "d-scheme", "e-scheme", "f-scheme", "g-scheme", "stillwater"]
        )
        XCTAssertFalse(collected.contains(where: { $0.hasPrefix("fb") || $0.hasPrefix("com.googleusercontent") || $0 == "nuxie-preview" }))

        let recorded = PreviewRequestRecorder()
        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_hdr","session_id":"ps_hdr","draft_id":"drf_1","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"platform_runtime_identifier":"com.acme.stillwater","facts":{"revision":1,"properties":{},"access":{},"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        var overrides = NuxieCoreOverrides()
        overrides.detectedURLSchemesHeader = "stillwater,stillwater-qa"
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_scheme_hdr"), overrides: overrides)
        try await NuxieSDK.shared.syncForTesting()

        let prodSync = try XCTUnwrap(recorded.requests.last(where: { $0.url?.path == "/v1/sync" }))
        XCTAssertEqual(prodSync.value(forHTTPHeaderField: "X-Nuxie-URL-Schemes"), "stillwater,stillwater-qa")

        // Enter preview mode and sync again -> `X-Nuxie-URL-Schemes` must NOT be sent on preview syncs.
        recorded.clear()
        _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_hdr")
        try await NuxieSDK.shared.syncForTesting()
        let previewSync = try XCTUnwrap(recorded.requests.last(where: { $0.url?.path == "/v1/sync" }))
        XCTAssertEqual(previewSync.value(forHTTPHeaderField: "X-Nuxie-Preview-Session"), "ps_tok_hdr")
        XCTAssertNil(previewSync.value(forHTTPHeaderField: "X-Nuxie-URL-Schemes"))
    }

    // MARK: - 8. Unified handleDeepLink Cold-Start Queue, previewMode Gates & Upgrade Wipe

    func testStaticHandleDeepLinkBuffersBeforeSetupDrainsWithExpAndClearsOnShutdown() async throws {
        let runner = RecordingPreviewRunner()
        PreviewMockURLProtocol.setHandler { request in
            if request.url?.path == "/v1/preview/redeem" {
                let body = Self.readBodyJSON(request)
                let tok = body["bootstrap_token"] as? String ?? ""
                let payload = """
                {"session_token":"ps_tok_cold","session_id":"ps_cold_\(tok)","draft_id":"drf_cold","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","initial_experience_id":null,"push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // Non-Nuxie URL returns false before setup without buffering.
        XCTAssertFalse(NuxieSDK.handleDeepLink(URL(string: "stillwater://profile/settings")!))

        // First preview URL buffered, second replaces it (single-slot last-write-wins).
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=stale_first")!))
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "https://acme.nuxie.app/nuxie-preview/plat_1#token=cold_final&exp=exp_from_url")!))

        // Shutdown before setup clears buffered link so it won't leak into an unrelated session.
        await NuxieSDK.shared.shutdown()

        // Buffer again for real cold-start drain test.
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "https://acme.nuxie.app/nuxie-preview/plat_1#token=cold_final&exp=exp_from_url")!))

        let config = makeConfig(apiKey: "pk_live_cold_start")
        config.nuxExperiences = runner
        try NuxieSDK.shared.setup(with: config)
        await NuxieSDK.shared.awaitPendingDeepLinkForTesting()

        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .previewSession)
        let activeState = await MainActor.run { NuxieSDK.shared.preview.state }
        XCTAssertEqual(activeState.session?.sessionId, "ps_cold_cold_final")
        XCTAssertEqual(activeState.session?.initialExperienceId, "exp_from_url")
        let presented = await runner.presentedIds()
        XCTAssertEqual(presented, ["exp_from_url"])
    }

    func testPreviewModeDisabledAndEnabledWithConfirmationSheet() async throws {
        let recorded = PreviewRequestRecorder()
        let confirmCalls = LockedIntBox()
        let shouldConfirm = LockedBoolBox()

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            if request.url?.path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_enabled","session_id":"ps_enabled","draft_id":"drf_1","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // 1. `.disabled` drops incoming links silently, makes canHandlePreviewURL false, and throws on manual call.
        let disabledConfig = makeConfig(apiKey: "pk_live_disabled")
        disabledConfig.previewMode = .disabled
        try NuxieSDK.shared.setup(with: disabledConfig)
        let previewURL = URL(string: "stillwater://nuxie-preview#token=boot_disabled")!
        XCTAssertFalse(NuxieSDK.shared.canHandlePreviewURL(previewURL))
        XCTAssertFalse(NuxieSDK.handleDeepLink(previewURL))
        let droppedDeepLink = try await NuxieSDK.shared.handleDeepLink(previewURL)
        XCTAssertNil(droppedDeepLink)
        let droppedPreview = try await NuxieSDK.shared.handlePreviewURL(previewURL)
        XCTAssertNil(droppedPreview)
        do {
            _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_disabled")
            XCTFail("Expected PreviewSessionError.previewDisabledInBuild")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .previewDisabledInBuild)
        }
        XCTAssertEqual(recorded.requests.count, 0)
        await NuxieSDK.shared.shutdown()

        // 2. `.enabled` on non-Debug/non-Simulator requires Layer 2 confirmation alert.
        let enabledConfig = makeConfig(apiKey: "pk_live_enabled")
        enabledConfig.previewMode = .enabled
        var overrides = NuxieCoreOverrides()
        overrides.debugBuild = false
        overrides.isSimulator = false
        overrides.isSandboxReceipt = false
        overrides.bundleIdentifier = "com.acme.app"
        overrides.confirmPreviewSession = {
            confirmCalls.increment()
            return shouldConfirm.value
        }
        try NuxieSDK.shared.setup(with: enabledConfig, overrides: overrides)

        // User taps Cancel -> handleDeepLink returns nil, startPreviewSession throws .userCancelled, 0 redeem requests.
        shouldConfirm.value = false
        let cancelledResult = try await NuxieSDK.shared.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_confirm")!)
        XCTAssertNil(cancelledResult)
        XCTAssertEqual(confirmCalls.value, 1)
        XCTAssertEqual(recorded.requests.count, 0)

        do {
            _ = try await NuxieSDK.shared.startPreviewSession(token: "boot_confirm")
            XCTFail("Expected PreviewSessionError.userCancelled")
        } catch let error as PreviewSessionError {
            XCTAssertEqual(error, .userCancelled)
        }
        XCTAssertEqual(confirmCalls.value, 2)
        XCTAssertEqual(recorded.requests.count, 0)

        // User taps Start Preview -> redeems cleanly!
        shouldConfirm.value = true
        let acceptedResult = try await NuxieSDK.shared.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_confirm")!)
        guard case .previewSession(let info) = acceptedResult else {
            return XCTFail("Expected .previewSession after accepting confirmation")
        }
        XCTAssertEqual(info.sessionId, "ps_enabled")
        XCTAssertEqual(confirmCalls.value, 3)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/redeem" }.count, 1)
    }

    func testAutomaticModeFreshInstallWaitsForSyncAndFailsClosedOnMatchingOrAbsentIdentifier() async throws {
        let recorded = PreviewRequestRecorder()
        let confirmCalls = LockedIntBox()
        let serverPlatformIdBox = LockedStringBox()

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let platformIdField = serverPlatformIdBox.value.map { "\"\($0)\"" } ?? "null"
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"platform_runtime_identifier":\(platformIdField),"facts":{"revision":1,"properties":{},"access":{},"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_qa","session_id":"ps_qa","draft_id":"drf_qa","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // Case A: Fresh install, server returns `null` platform_runtime_identifier -> FAIL CLOSED (0 redeems, 0 prompts).
        serverPlatformIdBox.value = nil
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_null")!))
        var overridesA = NuxieCoreOverrides()
        overridesA.debugBuild = false
        overridesA.isSimulator = false
        overridesA.isSandboxReceipt = false
        overridesA.bundleIdentifier = "com.acme.app"
        overridesA.confirmPreviewSession = { confirmCalls.increment(); return true }
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_fresh_null"), overrides: overridesA)
        await NuxieSDK.shared.awaitPendingDeepLinkForTesting()
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/sync" }.count, 1)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/redeem" }.count, 0)
        XCTAssertEqual(confirmCalls.value, 0)
        await NuxieSDK.shared.shutdown()

        // Case B: Fresh install, App Store binary bundleId MATCHES production platform_runtime_identifier -> FAIL CLOSED!
        recorded.clear()
        serverPlatformIdBox.value = "com.acme.app"
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_match")!))
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_fresh_match"), overrides: overridesA)
        await NuxieSDK.shared.awaitPendingDeepLinkForTesting()
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/sync" }.count, 1)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/redeem" }.count, 0)
        XCTAssertEqual(confirmCalls.value, 0)
        await NuxieSDK.shared.shutdown()

        // Case C: Fresh install, QA binary bundleId (`com.acme.app.qa`) DIFFERS from synced production (`com.acme.app`) ->
        // sync fires FIRST, then Layer 2 confirmation dialog runs, then `/v1/preview/redeem` succeeds!
        recorded.clear()
        serverPlatformIdBox.value = "com.acme.app"
        var overridesQA = overridesA
        overridesQA.bundleIdentifier = "com.acme.app.qa"
        XCTAssertTrue(NuxieSDK.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_qa")!))
        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_fresh_qa"), overrides: overridesQA)
        await NuxieSDK.shared.awaitPendingDeepLinkForTesting()
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .previewSession)
        XCTAssertEqual(confirmCalls.value, 1)
        let paths = recorded.requests.compactMap { $0.url?.path }
        let syncIndex = try XCTUnwrap(paths.firstIndex(of: "/v1/sync"))
        let redeemIndex = try XCTUnwrap(paths.firstIndex(of: "/v1/preview/redeem"))
        XCTAssertLessThan(syncIndex, redeemIndex, "Fresh install must await /v1/sync before /v1/preview/redeem")
    }

    func testInPlaceTestFlightToAppStoreUpgradeWipesPersistedPreviewWithZeroPreviewRequests() async throws {
        let recorded = PreviewRequestRecorder()
        let confirmCalls = LockedIntBox()

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            let previewHeader = request.value(forHTTPHeaderField: "X-Nuxie-Preview-Session")

            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_tf","session_id":"ps_tf","draft_id":"drf_tf","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let accessJSON = previewHeader != nil
                    ? #"{"draft_only":{"ends":null,"changed":"2026-01-01T00:00:00Z"}}"#
                    : #"{"prod_only":{"ends":null,"changed":"2026-01-01T00:00:00Z"}}"#
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"platform_runtime_identifier":"com.acme.app","facts":{"revision":1,"properties":{},"access":\(accessJSON),"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // 1. TestFlight install: seed Production cache AND enter an active PreviewSession.
        var testFlightOverrides = NuxieCoreOverrides()
        testFlightOverrides.debugBuild = false
        testFlightOverrides.isSimulator = false
        testFlightOverrides.isSandboxReceipt = true
        testFlightOverrides.bundleIdentifier = "com.acme.app"
        testFlightOverrides.confirmPreviewSession = { confirmCalls.increment(); return true }

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_upgrade"), overrides: testFlightOverrides)
        let prodInitial = try await NuxieSDK.shared.hasFeature("prod_only")
        XCTAssertTrue(prodInitial.allowed)

        let previewRes = try await NuxieSDK.shared.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_tf")!)
        guard case .previewSession = previewRes else {
            return XCTFail("Expected TestFlight build to enter preview after confirmation")
        }
        XCTAssertEqual(confirmCalls.value, 1)
        let draftCheck = try await NuxieSDK.shared.hasFeature("draft_only")
        XCTAssertTrue(draftCheck.allowed)

        // Verify preview state exists on disk before upgrade.
        let store = PreviewSessionStore(
            customStoragePath: tempDir,
            apiKey: "pk_live_upgrade",
            endpoint: SyncEndpoints.production
        )
        XCTAssertNotNil(store.load())
        await NuxieSDK.shared.shutdown()

        // 2. Overwrite in-place with App Store production binary (same bundle ID & build stamp, non-sandbox receipt).
        recorded.clear()
        var appStoreOverrides = NuxieCoreOverrides()
        appStoreOverrides.debugBuild = false
        appStoreOverrides.isSimulator = false
        appStoreOverrides.isSandboxReceipt = false
        appStoreOverrides.bundleIdentifier = "com.acme.app"

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_upgrade"), overrides: appStoreOverrides)

        // Persisted preview state must be wiped synchronously BEFORE any network request!
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        XCTAssertNil(store.load(), "Persisted preview state file must be deleted on upgrade")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.previewRootDirectory.path), "Isolated ps:* cache must be wiped on upgrade")
        XCTAssertEqual(
            recorded.requests.filter { $0.value(forHTTPHeaderField: "X-Nuxie-Preview-Session") != nil }.count,
            0,
            "Zero preview requests may fire after in-place upgrade to App Store build"
        )
        let (previewState, prodAllowed, draftLeaked) = await MainActor.run {
            (
                NuxieSDK.shared.preview.state,
                NuxieSDK.shared.features.isAllowed("prod_only"),
                NuxieSDK.shared.features.isAllowed("draft_only")
            )
        }
        XCTAssertEqual(previewState, .inactive)
        XCTAssertTrue(prodAllowed, "Untouched Production cache must hydrate cleanly after upgrade wipe")
        XCTAssertFalse(draftLeaked, "Wiped preview state must never bleed into Production")
    }

    func testStalePlatformRuntimeIdentifierClearedOnSubsequentSyncAndLifecycleChangeRejectsInFlightRedeem() async throws {
        let recorded = PreviewRequestRecorder()
        let serverPlatformIdBox = LockedStringBox()
        serverPlatformIdBox.value = "com.acme.app"

        PreviewMockURLProtocol.setHandler { request in
            recorded.record(request)
            let path = request.url?.path ?? ""
            if path == "/v1/sync" {
                let personId = Self.requestPersonId(request)
                let platformField = serverPlatformIdBox.value.map { "\"\($0)\"" } ?? "null"
                let payload = """
                {"taken":0,"now":"2026-01-01T00:00:00Z","id":"\(personId)","heard":"2026-01-01T00:00:00Z","revision":1,"platform_runtime_identifier":\(platformField),"facts":{"revision":1,"properties":{},"access":{},"assignments":{}}}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            if path == "/v1/preview/redeem" {
                let payload = """
                {"session_token":"ps_tok_stale","session_id":"ps_stale","draft_id":"drf_stale","pin_mode":"follow_head","build_id":"bld_1","state_generation":1,"clock_offset_secs":0,"expires_at":"2099-01-01T00:00:00Z","push_seq":0}
                """
                return (Self.httpResponse(request.url!, status: 200), Data(payload.utf8))
            }
            return (Self.httpResponse(request.url!, status: 200), Data("{}".utf8))
        }

        // 1. Sync caches `com.acme.app`, then a later sync omits it (`null`) -> must clear stale cache!
        var qaOverrides = NuxieCoreOverrides()
        qaOverrides.debugBuild = false
        qaOverrides.isSimulator = false
        qaOverrides.isSandboxReceipt = false
        qaOverrides.bundleIdentifier = "com.acme.app.qa"
        qaOverrides.confirmPreviewSession = { true }

        try NuxieSDK.shared.setup(with: makeConfig(apiKey: "pk_live_stale_id"), overrides: qaOverrides)
        try await NuxieSDK.shared.syncForTesting()
        let store = PreviewSessionStore(
            customStoragePath: tempDir,
            apiKey: "pk_live_stale_id",
            endpoint: SyncEndpoints.production
        )
        XCTAssertEqual(store.loadPlatformMetadata().platformRuntimeIdentifier, "com.acme.app")

        // Server now returns null -> subsequent sync clears stale cached identifier so `.automatic` fails closed!
        serverPlatformIdBox.value = nil
        try await NuxieSDK.shared.syncForTesting()
        XCTAssertNil(store.loadPlatformMetadata().platformRuntimeIdentifier)

        recorded.clear()
        let blockedAfterClear = try await NuxieSDK.shared.handleDeepLink(URL(string: "stillwater://nuxie-preview#token=boot_after_clear")!)
        XCTAssertNil(blockedAfterClear)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/redeem" }.count, 0)
        await NuxieSDK.shared.shutdown()

        // 2. Lifecycle change mid-confirmation rejects old redemption without mutating new lifecycle.
        recorded.clear()
        let confirmEntered = AsyncSignalBox()
        let confirmRelease = AsyncSignalBox()

        let enabledConfig = makeConfig(apiKey: "pk_live_gen_1")
        enabledConfig.previewMode = .enabled
        var gen1Overrides = NuxieCoreOverrides()
        gen1Overrides.debugBuild = false
        gen1Overrides.isSimulator = false
        gen1Overrides.isSandboxReceipt = false
        gen1Overrides.bundleIdentifier = "com.acme.app"
        gen1Overrides.confirmPreviewSession = {
            confirmEntered.signal()
            await confirmRelease.wait()
            return true
        }
        try NuxieSDK.shared.setup(with: enabledConfig, overrides: gen1Overrides)

        let inFlight1 = Task {
            try await NuxieSDK.shared.startPreviewSession(token: "boot_stale_gen_1")
        }
        await confirmEntered.wait()

        // Queue a SECOND preview request behind `previewTransitionGate` while the first awaits confirmation.
        let inFlight2 = Task {
            try await NuxieSDK.shared.startPreviewSession(token: "boot_stale_gen_2")
        }
        // Yield briefly so `inFlight2` captures generation 1 and parks on `previewTransitionGate`.
        try await Task.sleep(nanoseconds: 50_000_000)

        // Host shuts down and re-configures a fresh lifecycle (even with `.enabled`) while both are waiting.
        await NuxieSDK.shared.shutdown()
        let freshConfig = makeConfig(apiKey: "pk_live_gen_2")
        freshConfig.previewMode = .enabled
        try NuxieSDK.shared.setup(with: freshConfig)

        // Old confirmation resolves `true` -> BOTH stale requests MUST fail with `.notConfigured` and emit ZERO redeems!
        confirmRelease.signal()
        for task in [inFlight1, inFlight2] {
            do {
                _ = try await task.value
                XCTFail("Expected stale lifecycle redemption to fail with .notConfigured")
            } catch let error as PreviewSessionError {
                XCTAssertEqual(error, .notConfigured)
            }
        }
        XCTAssertEqual(NuxieSDK.shared.runtimeMode, .production)
        XCTAssertEqual(recorded.requests.filter { $0.url?.path == "/v1/preview/redeem" }.count, 0)
    }

    // MARK: - Helpers

    private func makeConfig(apiKey: String) -> NuxieConfiguration {
        let config = NuxieConfiguration(apiKey: apiKey)
        config.showPreviewOverlay = false
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.urlSession = urlSession
        config.testingOverrides.suppressBackgroundWork = true
        return config
    }

    private func makeDummyPublication() -> PrimerPublication {
        let json = """
        {
          "schema": "nuxie.nux-publication.v1",
          "experienceId": "exp_sim",
          "experienceVersionId": "ver_1",
          "versionNumber": 1,
          "environment": "live",
          "appPlatformId": "ap_ios",
          "buildId": "bld_1",
          "plan": {
            "key": "nux/plan.bin",
            "sha256": "\(String(repeating: "a", count: 64))",
            "sizeBytes": 16
          },
          "assets": []
        }
        """
        return try! JSONDecoder().decode(PrimerPublication.self, from: Data(json.utf8))
    }

    private static func httpResponse(
        _ url: URL,
        status: Int,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        var allHeaders = ["Content-Type": "application/json"]
        if let headers {
            for (k, v) in headers { allHeaders[k] = v }
        }
        return HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: allHeaders)!
    }

    private static func requestPersonId(_ request: URLRequest) -> String {
        let body = readBodyJSON(request)
        if let person = body["person"] as? [String: Any],
           let id = person["id"] as? String,
           !id.isEmpty
        {
            return id
        }
        if let id = body["id"] as? String, !id.isEmpty {
            return id
        }
        return "anon_fallback"
    }

    private static func readBodyJSON(_ request: URLRequest) -> [String: Any] {
        let data: Data
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n > 0 { acc.append(buf, count: n) } else { break }
            }
            data = acc
        } else {
            data = Data()
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

// MARK: - Test Doubles

private final class PreviewMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: Handler?

    static func setHandler(_ newHandler: Handler?) {
        lock.withLock { handler = newHandler }
    }

    static func reset() {
        setHandler(nil)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class PreviewRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { stored } }

    func record(_ request: URLRequest) {
        lock.withLock { stored.append(request) }
    }

    func clear() {
        lock.withLock { stored.removeAll() }
    }
}

private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = false
    var value: Bool {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: String?
    var value: String? {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
}

private final class AsyncSignalBox: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let list: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !fired else { return [] }
            fired = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        list.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyFired: Bool = lock.withLock {
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyFired {
                continuation.resume()
            }
        }
    }
}

private final class LockedIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw = 0
    var value: Int {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
    @discardableResult
    func increment() -> Int {
        lock.withLock {
            raw += 1
            return raw
        }
    }
}

@MainActor
private final class RecordingPreviewDelegate: NuxieDelegate {
    var states: [PreviewSessionState] = []
    var endedReasons: [PreviewSessionEndedReason] = []
    var showCommands: [(String, Int)] = []

    func nuxie(_ sdk: NuxieSDK, previewSessionStateDidChange state: PreviewSessionState) {
        states.append(state)
    }

    func nuxie(_ sdk: NuxieSDK, didReceivePreviewShowExperience experienceId: String, pushSeq: Int) {
        showCommands.append((experienceId, pushSeq))
    }

    func nuxie(_ sdk: NuxieSDK, previewSessionDidEnd reason: PreviewSessionEndedReason) {
        endedReasons.append(reason)
    }
}

private final class RecordingPreviewRunner: PrimerExperienceRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var presented: [String] = []

    func presentedIds() async -> [String] {
        lock.withLock { presented }
    }

    func begin(_ services: PrimerExperienceServices) async {}
    @MainActor func personIs(_ person: UInt64) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    @MainActor func presence(here: Bool) {}
    func offer(_ event: PrimerEvent) async {}
    func end() async {}
    @MainActor func presentPreviewExperience(_ experienceId: String) async {
        lock.withLock { presented.append(experienceId) }
    }
}

private final class CapturingServicesRunner: PrimerExperienceRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: PrimerExperienceServices?
    private var waiters: [CheckedContinuation<PrimerExperienceServices, Never>] = []

    func begin(_ services: PrimerExperienceServices) async {
        let pending: [CheckedContinuation<PrimerExperienceServices, Never>] = lock.withLock {
            captured = services
            let list = waiters
            waiters.removeAll()
            return list
        }
        pending.forEach { $0.resume(returning: services) }
    }

    func waitForServices() async throws -> PrimerExperienceServices {
        if let existing = lock.withLock({ captured }) {
            return existing
        }
        return await withCheckedContinuation { continuation in
            let immediate: PrimerExperienceServices? = lock.withLock {
                if let existing = captured { return existing }
                waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    @MainActor func personIs(_ person: UInt64) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    @MainActor func presence(here: Bool) {}
    func offer(_ event: PrimerEvent) async {}
    func end() async {
        lock.withLock { captured = nil }
    }
}

private actor TrackingNativeStoreKitAdapter: NativeStoreKitPurchasing {
    private(set) var purchaseCallCount = 0
    private(set) var restoreCallCount = 0

    func heldOriginalTransactionIds(productId: String) async -> Set<String> { [] }

    func purchase(product: StoreProduct) async -> NativePurchaseResult {
        purchaseCallCount += 1
        return .failed(StoreKitError.purchaseFailed(nil))
    }

    func restorePurchases() async -> NativeRestoreResult {
        restoreCallCount += 1
        return .noPurchases
    }
}

private actor TrackingStoreRecoverySources: StoreTransactionRecoverySources {
    private(set) var readCount = 0

    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        readCount += 1
        return []
    }

    func unfinishedTransactions() async -> [VerifiedStoreTransaction] {
        readCount += 1
        return []
    }
}

private final class TrackingPurchaseDelegate: NuxiePurchaseDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _purchaseCalls = 0
    private var _restoreCalls = 0

    var purchaseCalls: Int { lock.withLock { _purchaseCalls } }
    var restoreCalls: Int { lock.withLock { _restoreCalls } }

    func purchase(product: StoreProduct) async -> PurchaseResult {
        lock.withLock { _purchaseCalls += 1 }
        return .cancelled
    }

    func restorePurchases() async -> RestoreResult {
        lock.withLock { _restoreCalls += 1 }
        return .noPurchases
    }
}
