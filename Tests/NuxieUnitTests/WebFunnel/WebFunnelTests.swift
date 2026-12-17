import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

private actor WebFunnelMockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey = "pk_test_webfunnel"
    nonisolated let baseURL = SyncEndpoints.staging

    var syncRequests: [SyncRequest] = []
    var serverDistinctId: String?
    var syncHandler: (@Sendable (SyncRequest, Int, String) async throws -> SyncResponse)?

    func setSyncHandler(_ handler: @escaping @Sendable (SyncRequest, Int, String) async throws -> SyncResponse) {
        syncHandler = handler
    }

    func syncCount() -> Int {
        syncRequests.count
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        let index = syncRequests.count
        syncRequests.append(request)
        if let target = request.items.compactMap(\.payload.identityTarget).last {
            serverDistinctId = target
        }
        let resolvedId = serverDistinctId ?? request.person.id
        if let syncHandler {
            return try await syncHandler(request, index, resolvedId)
        }
        return SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: resolvedId,
            heard: Date(),
            revision: Int64(index + 1)
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: SyncFacts(revision: 1))
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        SyncSpendResponse(
            now: Date(),
            operation: request.operation,
            feature: request.feature,
            amount: request.amount,
            spent: true,
            balance: 0,
            unlimited: false
        )
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "ok", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        .notModified(etag: ifNoneMatch)
    }
}

private actor MockWebFunnelApi: WebFunnelApiProtocol {
    nonisolated let apiKey = "pk_test_webfunnel"
    nonisolated let baseURL = WebFunnelEndpoints.staging

    struct RedeemCall: Sendable {
        let token: String
        let installId: UUID
        let distinctId: String
    }

    struct PrepareCall: Sendable {
        let request: WebBreakoutRequest
        let installId: UUID
        let distinctId: String
    }

    var redeemCalls: [RedeemCall] = []
    var prepareCalls: [PrepareCall] = []
    var redeemHandler: (@Sendable (RedeemCall, Int) async throws -> WebClaimRedemptionResult)?
    var prepareHandler: (@Sendable (PrepareCall, Int) async throws -> WebBreakoutSession)?

    func setRedeemHandler(
        _ handler: @escaping @Sendable (RedeemCall, Int) async throws -> WebClaimRedemptionResult
    ) {
        redeemHandler = handler
    }

    func setPrepareHandler(
        _ handler: @escaping @Sendable (PrepareCall, Int) async throws -> WebBreakoutSession
    ) {
        prepareHandler = handler
    }

    func redeemClaim(
        token: String,
        installId: UUID,
        distinctId: String
    ) async throws -> WebClaimRedemptionResult {
        let call = RedeemCall(token: token, installId: installId, distinctId: distinctId)
        let index = redeemCalls.count
        redeemCalls.append(call)
        if let redeemHandler {
            return try await redeemHandler(call, index)
        }
        return WebClaimRedemptionResult(
            status: "redeemed",
            outcome: "folded_web_person",
            kind: "web_claim",
            personId: UUID().uuidString.lowercased(),
            verifiedEmail: "buyer@example.com",
            stripeCustomerId: "cus_test_123",
            entitlements: ["pro": true]
        )
    }

    func prepareBreakout(
        request: WebBreakoutRequest,
        installId: UUID,
        distinctId: String
    ) async throws -> WebBreakoutSession {
        let call = PrepareCall(request: request, installId: installId, distinctId: distinctId)
        let index = prepareCalls.count
        prepareCalls.append(call)
        if let prepareHandler {
            return try await prepareHandler(call, index)
        }
        return WebBreakoutSession(
            breakoutId: "brk_default",
            entryURL: URL(string: "https://demo.nuxie.app/b/entry_token_0123456789abcdef")!,
            expiresAt: Date().addingTimeInterval(900)
        )
    }
}

@MainActor
private final class RecordingWebClaimDelegate: NuxieDelegate {
    var redeemedClaims: [WebClaimRedemptionResult] = []
    var featureChanges: [(String, FeatureAccess?, FeatureAccess)] = []

    func featureAccessDidChange(_ featureId: String, from oldValue: FeatureAccess?, to newValue: FeatureAccess) {
        featureChanges.append((featureId, oldValue, newValue))
    }

    func nuxie(_ sdk: NuxieSDK, didRedeemWebClaim result: WebClaimRedemptionResult) {
        redeemedClaims.append(result)
    }
}

private final class LockedURLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var result: Bool = true

    func record(_ url: URL) -> Bool {
        lock.withLock {
            urls.append(url)
            return result
        }
    }

    var openedURLs: [URL] {
        lock.withLock { urls }
    }
}

private final class LockedOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    var values: [String] {
        lock.withLock { entries }
    }
}

final class WebFunnelTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        StubURLProtocol.reset()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebFunnelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await NuxieSDK.shared.shutdown()
        NuxieSDK.shared.delegate = nil
        StubURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    private func makeStubURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeConfig(apiKey: String = "pk_test_webfunnel") -> NuxieConfiguration {
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = false
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true
        return config
    }

    // MARK: - URL Parsing

    func testURLParserExtractsPathAndQueryTokens() {
        let token = "AbCdEf0123456789_-TokenValue43CharsLong1234"

        let hosted = URL(string: "https://calm.nuxie.app/r/\(token)")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: hosted), token)
        XCTAssertTrue(NuxieSDK.shared.canHandleWebClaimURL(hosted))

        let customDomainTrailingSlash = URL(string: "https://start.example.com/r/\(token)/?ul_retry=1")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: customDomainTrailingSlash), token)

        let platformScoped = URL(string: "https://nuxie-api-staging.basisdev.workers.dev/funnels/ap_web_123/r/\(token)")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: platformScoped), token)

        let nuxieClaimQuery = URL(string: "https://myapp.onelink.me/AbCd?nuxie_claim=\(token)")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: nuxieClaimQuery), token)

        let appsFlyerQuery = URL(string: "https://myapp.onelink.me/AbCd?deep_link_sub1=\(token)")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: appsFlyerQuery), token)

        let customScheme = URL(string: "myapp://unlock?nuxie_claim=\(token)")!
        XCTAssertEqual(WebClaimURLParser.extractToken(from: customScheme), token)

        let customParam = URL(string: "https://branch.example.com/open?my_claim=\(token)&nuxie_claim=ignored_other_token_12345")!
        XCTAssertEqual(
            WebClaimURLParser.extractToken(from: customParam, claimQueryParameter: "my_claim"),
            token
        )
    }

    func testURLParserRejectsInvalidTokensExtraSegmentsAndBlockedSchemes() {
        let validToken = "ValidToken0123456789abcdef"

        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/r/short")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/r/\(validToken)/extra")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/r/part1%2Fpart2_1234567890")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/funnels/bad!id/r/\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/paywall/annual")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "javascript:alert(1)?nuxie_claim=\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "file:///tmp/x?nuxie_claim=\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://myapp.onelink.me/AbCd?deep_link_sub1=winter.campaign.2026")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/r/token+with+plus_12345")!))
        XCTAssertNil(WebClaimURLParser.validateToken(String(repeating: "a", count: 257)))
        XCTAssertNil(WebClaimURLParser.validateToken("token with spaces 123456"))

        XCTAssertTrue(WebClaimURLParser.isSafeWebDestination(URL(string: "https://calm.nuxie.app/b/abc")!))
        XCTAssertTrue(WebClaimURLParser.isSafeWebDestination(URL(string: "http://localhost:8083/b/abc")!))
        XCTAssertFalse(WebClaimURLParser.isSafeWebDestination(URL(string: "http://example.com/b/abc")!))
        XCTAssertFalse(WebClaimURLParser.isSafeWebDestination(URL(string: "https://user:pass@calm.nuxie.app/b/abc")!))
    }

    // MARK: - Endpoint Configuration

    func testWebApiEndpointResolution() {
        let prodConfig = NuxieConfiguration(apiKey: "pk_live_123")
        prodConfig.environment = .production
        let prodSnap = NuxieSetupConfiguration(from: prodConfig)
        XCTAssertEqual(prodSnap.apiEndpoint, SyncEndpoints.production)
        XCTAssertEqual(prodSnap.webApiEndpoint, WebFunnelEndpoints.production)

        let devConfig = NuxieConfiguration(apiKey: "pk_test_123")
        devConfig.environment = .development
        let devSnap = NuxieSetupConfiguration(from: devConfig)
        XCTAssertEqual(devSnap.apiEndpoint, SyncEndpoints.staging)
        XCTAssertEqual(devSnap.webApiEndpoint, WebFunnelEndpoints.staging)

        let localOverride = URL(string: "http://127.0.0.1:8083")!
        devConfig.testingOverrides.apiEndpoint = localOverride
        let singleHostSnap = NuxieSetupConfiguration(from: devConfig)
        XCTAssertEqual(singleHostSnap.apiEndpoint, localOverride)
        XCTAssertEqual(singleHostSnap.webApiEndpoint, localOverride)

        let splitWebOverride = URL(string: "http://127.0.0.1:9090")!
        devConfig.testingOverrides.webApiEndpoint = splitWebOverride
        let splitHostSnap = NuxieSetupConfiguration(from: devConfig)
        XCTAssertEqual(splitHostSnap.apiEndpoint, localOverride)
        XCTAssertEqual(splitHostSnap.webApiEndpoint, splitWebOverride)
    }

    // MARK: - Wire Serialization & Deserialization

    func testWebFunnelApiRedeemClaimWireFormatAndDecoding() async throws {
        let apiURL = URL(string: "https://api.nuxie.test")!
        let installId = UUID()
        let token = "ClaimToken_0123456789abcdef_XYZ"
        let capturedLock = NSLock()
        var capturedAuth: String?
        var capturedBodyKeys: Set<String> = []
        var capturedBody: [String: Any] = [:]

        StubURLProtocol.register(
            matcher: { $0.url?.path == "/v1/web/claims/redeem" && $0.httpMethod == "POST" },
            handler: { request in
                let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                capturedLock.withLock {
                    capturedAuth = request.value(forHTTPHeaderField: "Authorization")
                    capturedBodyKeys = Set(json.keys)
                    capturedBody = json
                }
                let payload: [String: Any] = [
                    "object": "web_claim_redemption",
                    "status": "redeemed",
                    "outcome": "folded_web_person",
                    "kind": "breakout_return",
                    "person_id": "11111111-2222-3333-4444-555555555555",
                    "verified_email": "alex@example.com",
                    "stripe_customer_id": "cus_live_999",
                    "entitlements": ["pro": true],
                    "features": [
                        "pro": [
                            "active": true,
                            "unlimited": true,
                            "ends_at": "2027-01-15T12:00:00.000Z",
                        ],
                        "credits": [
                            "active": true,
                            "unlimited": false,
                            "balance": 250,
                            "ends_at": NSNull(),
                        ],
                    ],
                    "web_context": [
                        "experience_id": "exp_onboarding",
                        "product_id": "prod_annual",
                        "return_screen": "welcome",
                        "quiz_answers": ["goal": "sleep", "streak": 7, "coach": true],
                        "attribution": ["utm_source": "tiktok", "utm_campaign": "q4"],
                    ],
                    "breakout_id": "brk_abc123",
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, data)
            }
        )

        let api = WebFunnelApi(
            apiKey: "pk_test_secret_key",
            baseURL: apiURL,
            urlSession: makeStubURLSession()
        )
        let result = try await api.redeemClaim(
            token: token,
            installId: installId,
            distinctId: "user_42"
        )

        capturedLock.withLock {
            XCTAssertEqual(capturedAuth, "Bearer pk_test_secret_key")
            XCTAssertEqual(capturedBodyKeys, ["token", "install_id", "distinct_id"])
            XCTAssertNil(capturedBody["key"])
            XCTAssertEqual(capturedBody["token"] as? String, token)
            XCTAssertEqual(capturedBody["install_id"] as? String, installId.uuidString.lowercased())
            XCTAssertEqual(capturedBody["distinct_id"] as? String, "user_42")
        }

        XCTAssertEqual(result.status, "redeemed")
        XCTAssertEqual(result.outcome, "folded_web_person")
        XCTAssertEqual(result.kind, "breakout_return")
        XCTAssertTrue(result.isBreakoutReturn)
        XCTAssertEqual(result.personId, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(result.verifiedEmail, "alex@example.com")
        XCTAssertEqual(result.stripeCustomerId, "cus_live_999")
        XCTAssertEqual(result.entitlements, ["pro": true])
        XCTAssertEqual(result.features["pro"]?.active, true)
        XCTAssertEqual(result.features["pro"]?.unlimited, true)
        XCTAssertNotNil(result.features["pro"]?.endsAt)
        XCTAssertEqual(result.features["credits"]?.balance, 250)
        XCTAssertEqual(result.webContext?.experienceId, "exp_onboarding")
        XCTAssertEqual(result.webContext?.productId, "prod_annual")
        XCTAssertEqual(result.webContext?.returnScreen, "welcome")
        XCTAssertEqual(result.webContext?.quizAnswers["goal"], .string("sleep"))
        XCTAssertEqual(result.webContext?.quizAnswers["streak"], .int(7))
        XCTAssertEqual(result.webContext?.quizAnswers["coach"], .bool(true))
        XCTAssertEqual(result.webContext?.attribution["utm_source"], "tiktok")
        XCTAssertEqual(result.breakoutId, "brk_abc123")
    }

    func testWebFunnelApiPrepareBreakoutWireFormatAndErrorMapping() async throws {
        let apiURL = URL(string: "https://api.nuxie.test")!
        let installId = UUID()
        let capturedLock = NSLock()
        var capturedBody: [String: Any] = [:]

        StubURLProtocol.register(
            matcher: { $0.url?.path == "/v1/web/breakouts/prepare" && $0.httpMethod == "POST" },
            handler: { request in
                let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                capturedLock.withLock { capturedBody = json }
                let payload: [String: Any] = [
                    "object": "web_breakout",
                    "breakout_id": "brk_987",
                    "entry_url": "https://calm.nuxie.app/b/entryToken_0123456789abcdef",
                    "expires_at": "2027-01-15T12:15:00.000Z",
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 201,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, data)
            }
        )

        let api = WebFunnelApi(
            apiKey: "pk_test_breakout",
            baseURL: apiURL,
            urlSession: makeStubURLSession()
        )
        let session = try await api.prepareBreakout(
            request: WebBreakoutRequest(
                experienceId: "exp_paywall",
                productId: "prod_pro_yearly",
                variantId: "var_b",
                locale: "en-US",
                screenState: ["step": .int(2), "annual": .bool(true)],
                customerEmail: "buyer@example.com"
            ),
            installId: installId,
            distinctId: "user_99"
        )

        capturedLock.withLock {
            XCTAssertNil(capturedBody["key"])
            XCTAssertEqual(capturedBody["distinct_id"] as? String, "user_99")
            XCTAssertEqual(capturedBody["install_id"] as? String, installId.uuidString.lowercased())
            XCTAssertEqual(capturedBody["experience_id"] as? String, "exp_paywall")
            XCTAssertEqual(capturedBody["product_id"] as? String, "prod_pro_yearly")
            XCTAssertEqual(capturedBody["variant_id"] as? String, "var_b")
            XCTAssertEqual(capturedBody["locale"] as? String, "en-US")
            XCTAssertEqual(capturedBody["customer_email"] as? String, "buyer@example.com")
            let state = capturedBody["screen_state"] as? [String: Any]
            XCTAssertEqual(state?["step"] as? Int, 2)
            XCTAssertEqual(state?["annual"] as? Bool, true)
        }
        XCTAssertEqual(session.breakoutId, "brk_987")
        XCTAssertEqual(session.entryURL.absoluteString, "https://calm.nuxie.app/b/entryToken_0123456789abcdef")

        // Verify error mapping preserves `manage_url`, `Retry-After`, and retryability.
        StubURLProtocol.reset()
        StubURLProtocol.register(
            matcher: { $0.url?.path == "/v1/web/claims/redeem" },
            handler: { request in
                let payload: [String: Any] = [
                    "error": [
                        "code": "claim_expired",
                        "message": "This activation link has expired.",
                        "type": "client_error",
                        "manage_url": "https://calm.nuxie.app/manage",
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 410,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, data)
            }
        )

        do {
            _ = try await api.redeemClaim(
                token: "ExpiredToken_0123456789abcdef",
                installId: installId,
                distinctId: "user_99"
            )
            XCTFail("Expected claim_expired error")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "claim_expired")
            XCTAssertEqual(error.statusCode, 410)
            XCTAssertEqual(error.manageURL?.absoluteString, "https://calm.nuxie.app/manage")
            XCTAssertFalse(error.isRetryable)
        }
    }

    // MARK: - SDK End-to-End Flows

    func testHandleDeepLinkSyncsFirstRedeemsRefreshesFeaturesAndNotifiesDelegate() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let callOrder = LockedOrderRecorder()

        await syncApi.setSyncHandler { request, index, resolvedId in
            callOrder.append("sync:\(index)")
            let facts: SyncFacts? = index >= 1
                ? SyncFacts(
                    revision: Int64(index + 1),
                    access: [
                        "pro": SyncFactAccess(
                            ends: baseNow.addingTimeInterval(3600),
                            changed: baseNow
                        )
                    ]
                )
                : SyncFacts(revision: 1, access: [:])
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: facts
            )
        }

        await webApi.setRedeemHandler { call, _ in
            callOrder.append("redeem:\(call.distinctId)")
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "folded_web_person",
                kind: "web_claim",
                personId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                verifiedEmail: "pro@example.com",
                stripeCustomerId: "cus_pro",
                entitlements: ["pro": true],
                webContext: WebClaimContext(
                    experienceId: "exp_quiz",
                    quizAnswers: ["goal": .string("focus")]
                )
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock

        let delegate = await MainActor.run { RecordingWebClaimDelegate() }
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")

        // Non-claim URL returns nil without hitting network.
        let ignored = try await NuxieSDK.shared.handleDeepLink(URL(string: "https://calm.nuxie.app/pricing")!)
        XCTAssertNil(ignored)
        let syncsBefore = await syncApi.syncCount()
        XCTAssertEqual(syncsBefore, 0)

        let claimURL = URL(string: "https://calm.nuxie.app/r/ClaimToken_0123456789abcdef_Alice")!
        let result = try await NuxieSDK.shared.handleDeepLink(claimURL)
        XCTAssertEqual(result?.status, "redeemed")
        XCTAssertEqual(result?.verifiedEmail, "pro@example.com")
        XCTAssertEqual(result?.webContext?.quizAnswers["goal"], .string("focus"))

        XCTAssertEqual(callOrder.values, ["sync:0", "redeem:user_alice", "sync:1"])

        let proAccess = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(proAccess.allowed)

        let delegateClaims = await MainActor.run { delegate.redeemedClaims }
        XCTAssertEqual(delegateClaims.count, 1)
        XCTAssertEqual(delegateClaims.first?.verifiedEmail, "pro@example.com")
    }

    func testRedeemWebClaimRetriesInProgressConflictAndSurvivesPostRefreshFailure() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let sleep = MockSleepProvider()
        sleep.shouldCompleteImmediately = true
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()

        await syncApi.setSyncHandler { request, index, resolvedId in
            if index >= 1 {
                throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "transient post-claim blip")
            }
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: 1,
                facts: SyncFacts(revision: 1, access: [:])
            )
        }

        await webApi.setRedeemHandler { _, attempt in
            if attempt == 0 {
                throw WebFunnelError(
                    code: "claim_redemption_in_progress",
                    message: "Redemption in progress",
                    statusCode: 409,
                    retryAfter: 2,
                    isRetryable: true
                )
            }
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "attached_purchase",
                kind: "web_claim",
                entitlements: ["pro": true]
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = sleep

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)

        let result = try await NuxieSDK.shared.redeemWebClaim(token: "RetryToken_0123456789abcdef")
        XCTAssertEqual(result.outcome, "attached_purchase")

        let attempts = await webApi.redeemCalls.count
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(sleep.sleepCalls.map(\.duration), [2.0])
    }

    func testStartWebBreakoutSyncsOpensBrowserAndReconcilesOnForeground() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()

        await syncApi.setSyncHandler { request, index, resolvedId in
            let access: [String: SyncFactAccess] = index >= 1
                ? ["pro": SyncFactAccess(ends: baseNow.addingTimeInterval(3600), changed: baseNow)]
                : [:]
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: access)
            )
        }

        let entryURL = URL(string: "https://calm.nuxie.app/b/breakoutEntry_0123456789abcdef")!
        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_session_1",
                entryURL: entryURL,
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.openExternalURL = { url in browser.record(url) }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)

        let session = try await NuxieSDK.shared.startWebBreakout(
            WebBreakoutRequest(
                experienceId: "exp_paywall",
                productId: "prod_annual",
                variantId: "v1",
                locale: "en-US",
                screenState: ["plan": .string("annual")],
                customerEmail: "user@example.com"
            )
        )
        XCTAssertEqual(session.breakoutId, "brk_session_1")
        XCTAssertEqual(browser.openedURLs, [entryURL])

        let prepareCount = await webApi.prepareCalls.count
        XCTAssertEqual(prepareCount, 1)
        let syncsAfterStart = await syncApi.syncCount()
        XCTAssertEqual(syncsAfterStart, 1)

        // Manual app switch back from browser triggers foreground reconciliation & unlocks pro.
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let proAfterReturn = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(proAfterReturn.allowed)
        let syncsAfterConfirmedUnlock = await syncApi.syncCount()
        XCTAssertEqual(syncsAfterConfirmedUnlock, 2)

        // Once access is confirmed, subsequent foreground events do not re-sync unnecessarily.
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let syncsAfterSecondForeground = await syncApi.syncCount()
        XCTAssertEqual(syncsAfterSecondForeground, 2)

        // Expired session cannot be opened.
        let expired = WebBreakoutSession(
            breakoutId: "brk_old",
            entryURL: entryURL,
            expiresAt: baseNow.addingTimeInterval(-1)
        )
        do {
            try await NuxieSDK.shared.openWebBreakout(expired)
            XCTFail("Expected breakout_expired")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "breakout_expired")
        }

        // Browser launch failure surfaces browser_launch_failed.
        browser.result = false
        do {
            try await NuxieSDK.shared.openWebBreakout(session)
            XCTFail("Expected browser_launch_failed")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "browser_launch_failed")
        }
    }

    func testRedeemResyncsAndRetriesOnUnverifiedRecipient() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()

        await syncApi.setSyncHandler { request, index, resolvedId in
            let access: [String: SyncFactAccess] = index >= 2
                ? ["pro": SyncFactAccess(ends: baseNow.addingTimeInterval(3600), changed: baseNow)]
                : [:]
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: access)
            )
        }

        await webApi.setRedeemHandler { _, attempt in
            if attempt == 0 {
                throw WebFunnelError(
                    code: "claim_recipient_unverified",
                    message: "Install is not yet bound in Device.",
                    statusCode: 403,
                    isRetryable: true
                )
            }
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "merged",
                kind: "web_claim",
                entitlements: ["pro": true]
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)

        let result = try await NuxieSDK.shared.redeemWebClaim(token: "UnverifiedRetry_0123456789abcdef")
        XCTAssertEqual(result.outcome, "merged")
        let redeemCount = await webApi.redeemCalls.count
        XCTAssertEqual(redeemCount, 2)
        // Initial sync + resync after 403 + post-commit refresh sync.
        let syncCount = await syncApi.syncCount()
        XCTAssertEqual(syncCount, 3)
    }

    func testBreakoutRejectsStaleIdentityUsesServerClockAndPreservesUnrelatedPendingSession() async throws {
        // Local device clock is 30 minutes ahead of server clock.
        let serverNow = Date(timeIntervalSince1970: 1_760_000_000)
        let skewedDeviceClock = MockDateProvider(initialDate: serverNow.addingTimeInterval(1800))
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()

        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: serverNow,
                id: resolvedId,
                heard: serverNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: [:])
            )
        }

        let entryURL = URL(string: "https://calm.nuxie.app/b/skewedClock_0123456789abcdef")!
        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_current",
                entryURL: entryURL,
                // 15 minutes after serverNow, which is 15 minutes BEFORE skewedDeviceClock!
                expiresAt: serverNow.addingTimeInterval(900)
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = skewedDeviceClock
        overrides.openExternalURL = { url in browser.record(url) }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")

        // Opening succeeds despite local clock being 30 minutes fast because synced server clock is used.
        let aliceSession = try await NuxieSDK.shared.prepareWebBreakout(
            WebBreakoutRequest(experienceId: "exp_paywall", productId: "prod_annual")
        )
        try await NuxieSDK.shared.openWebBreakout(aliceSession)
        XCTAssertEqual(browser.openedURLs, [entryURL])

        // A delayed return for an older breakout ID must NOT clear the active `brk_current` pending session.
        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "breakout_return",
                breakoutId: "brk_older_unrelated"
            )
        }
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "OlderBreakoutToken_0123456789abc")
        let syncsBeforeForeground = await syncApi.syncCount()
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let syncsAfterForeground = await syncApi.syncCount()
        XCTAssertEqual(syncsAfterForeground, syncsBeforeForeground + 1)

        // Switching accounts rejects opening Alice's prepared session.
        NuxieSDK.shared.identify("user_bob")
        do {
            try await NuxieSDK.shared.openWebBreakout(aliceSession)
            XCTFail("Expected breakout_identity_mismatch after switching accounts")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "breakout_identity_mismatch")
            XCTAssertFalse(error.isRetryable)
        }
        XCTAssertEqual(browser.openedURLs.count, 1)
    }

    func testRedeemSuppressesDelegateAfterMidFlightIdentitySwitchAndMapsPermanentSyncFailures() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()

        await webApi.setRedeemHandler { _, _ in
            // Simulate user switching accounts while the claim HTTP call is in flight.
            NuxieSDK.shared.identify("user_bob")
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "merged",
                kind: "web_claim",
                verifiedEmail: "alice@example.com",
                entitlements: ["pro": true]
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock

        let delegate = await MainActor.run { RecordingWebClaimDelegate() }
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")

        let result = try await NuxieSDK.shared.redeemWebClaim(token: "MidFlightSwitch_0123456789abcdef")
        XCTAssertEqual(result.verifiedEmail, "alice@example.com")
        let delegateClaims = await MainActor.run { delegate.redeemedClaims }
        XCTAssertTrue(delegateClaims.isEmpty, "Delegate must not receive Alice's claim after switching to Bob")

        // Prerequisite 410 Gone maps to non-retryable install_tombstoned immediately.
        await syncApi.setSyncHandler { _, _, _ in
            throw NuxieSyncApiError.gone(message: "Install erased")
        }
        do {
            _ = try await NuxieSDK.shared.prepareWebBreakout(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "prod_annual")
            )
            XCTFail("Expected install_tombstoned")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "install_tombstoned")
            XCTAssertEqual(error.statusCode, 410)
            XCTAssertFalse(error.isRetryable)
        }
    }

    func testPurchaseViaBreakoutResolvesCompletedOnMatchingBreakoutReturnAndIgnoresMismatchedClaims() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let browserOpened = expectation(description: "Breakout browser opened")

        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }

        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_in_place_1",
                entryURL: URL(string: "https://calm.nuxie.app/b/brk_in_place_entry")!,
                expiresAt: baseNow.addingTimeInterval(600)
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = ZeroSleepProvider()
        overrides.openExternalURL = { url in
            let opened = browser.record(url)
            browserOpened.fulfill()
            return opened
        }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")
        try await NuxieSDK.shared.syncForTesting()

        let purchaseTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_web_yearly")
            )
        }
        await fulfillment(of: [browserOpened], timeout: 5)

        // A mismatched breakout_return claim must NOT resolve the active purchase waiter.
        await webApi.setRedeemHandler { call, _ in
            if call.token == "WrongBreakout_0123456789abcdef" {
                return WebClaimRedemptionResult(
                    status: "redeemed",
                    outcome: "same_person",
                    kind: "breakout_return",
                    breakoutId: "brk_other_session"
                )
            }
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "breakout_return",
                entitlements: ["pro": true],
                breakoutId: "brk_in_place_1"
            )
        }

        _ = try await NuxieSDK.shared.redeemWebClaim(token: "WrongBreakout_0123456789abcdef")

        // Matching breakout_return resolves the waiting purchase in place as .completed.
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "MatchBreakout_0123456789abcdef")
        let outcome = await purchaseTask.value
        XCTAssertEqual(outcome, .completed)
    }

    func testPurchaseViaBreakoutManualForegroundReturnConfirmsAccessOrUnblocksCanceled() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let grantBox = LockedValueBox(false)
        let breakoutCounter = LockedValueBox(0)

        await syncApi.setSyncHandler { request, index, resolvedId in
            let access: [String: SyncFactAccess] = grantBox.get()
                ? ["pro": SyncFactAccess(ends: baseNow.addingTimeInterval(3600), changed: baseNow)]
                : [:]
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: access)
            )
        }

        await webApi.setPrepareHandler { _, _ in
            let idx = breakoutCounter.modify { current -> Int in
                current += 1
                return current
            }
            return WebBreakoutSession(
                breakoutId: "brk_manual_\(idx)",
                entryURL: URL(string: "https://calm.nuxie.app/b/brk_manual_\(idx)")!,
                expiresAt: baseNow.addingTimeInterval(600)
            )
        }

        var openedExpectation = expectation(description: "First breakout opened")
        let expectationBox = LockedValueBox<XCTestExpectation?>(openedExpectation)

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = ZeroSleepProvider()
        overrides.openExternalURL = { url in
            let opened = browser.record(url)
            let exp = expectationBox.modify { current -> XCTestExpectation? in
                let taken = current
                current = nil
                return taken
            }
            exp?.fulfill()
            return opened
        }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")
        try await NuxieSDK.shared.syncForTesting()

        // Case 1: User returns manually without paying -> unblocks paywall with .canceled,
        // while keeping passive pendingBreakout alive for a delayed settlement.
        let canceledTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_web_yearly")
            )
        }
        await fulfillment(of: [openedExpectation], timeout: 5)
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let canceledOutcome = await canceledTask.value
        XCTAssertEqual(canceledOutcome, .canceled)

        // Delayed payment settles later -> passive reconciliation still refreshes and unlocks!
        grantBox.set(true)
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let proAfterDelayed = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(proAfterDelayed.allowed)

        // Case 2: Manual return after newly granted credit/feature resolves in-place as .completed.
        grantBox.set(false)
        _ = try await NuxieSDK.shared.refreshFeatures()
        openedExpectation = expectation(description: "Second breakout opened")
        expectationBox.set(openedExpectation)
        let completedTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_web_yearly")
            )
        }
        await fulfillment(of: [openedExpectation], timeout: 5)
        grantBox.set(true)
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let completedOutcome = await completedTask.value
        XCTAssertEqual(completedOutcome, .completed)

        // Case 3: Identity change mid-Breakout cancels waiting purchase cleanly.
        grantBox.set(false)
        openedExpectation = expectation(description: "Third breakout opened")
        expectationBox.set(openedExpectation)
        let switchTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_web_yearly")
            )
        }
        await fulfillment(of: [openedExpectation], timeout: 5)
        NuxieSDK.shared.identify("user_bob")
        let switchedOutcome = await switchTask.value
        XCTAssertEqual(switchedOutcome, .canceled)
    }

    func testUnrelatedClaimGrantDoesNotFalselyCompleteWaitingBreakoutOnForegroundReturn() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let grantUnrelated = LockedValueBox(false)
        let browserOpened = expectation(description: "Waiting breakout opened")

        await syncApi.setSyncHandler { request, index, resolvedId in
            let access: [String: SyncFactAccess] = grantUnrelated.get()
                ? [
                    "unrelated_addon": SyncFactAccess(
                        ends: baseNow.addingTimeInterval(3600),
                        changed: baseNow
                    ),
                ]
                : [:]
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: access)
            )
        }

        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_waiting_for_pro",
                entryURL: URL(string: "https://calm.nuxie.app/b/brk_waiting_for_pro")!,
                expiresAt: baseNow.addingTimeInterval(600)
            )
        }
        await webApi.setRedeemHandler { _, _ in
            grantUnrelated.set(true)
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "breakout_return",
                entitlements: ["unrelated_addon": true],
                breakoutId: "brk_different_session"
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = ZeroSleepProvider()
        overrides.openExternalURL = { url in
            let opened = browser.record(url)
            browserOpened.fulfill()
            return opened
        }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")
        try await NuxieSDK.shared.syncForTesting()

        let waitingTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_pro_yearly")
            )
        }
        await fulfillment(of: [browserOpened], timeout: 5)

        // Redeem a different breakout session granting an unrelated feature.
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "OtherBreakout_0123456789abcdef")
        let addonAccess = try await NuxieSDK.shared.hasFeature("unrelated_addon")
        XCTAssertTrue(addonAccess.allowed)

        // Manual foreground return must NOT mistake the unrelated claim's grant for the waiting Breakout.
        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let outcome = await waitingTask.value
        XCTAssertEqual(outcome, .canceled)
    }

    func testPurchaseViaBreakoutPreservesPendingGrantWhenUnrelatedClaimRedeems() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let browserOpened = expectation(description: "Breakout browser opened")
        let grantBoth = LockedValueBox(false)

        await syncApi.setSyncHandler { request, index, resolvedId in
            let access: [String: SyncFactAccess] = grantBoth.get()
                ? [
                    "unrelated_addon": SyncFactAccess(ends: baseNow.addingTimeInterval(3600), changed: baseNow),
                    "pro": SyncFactAccess(ends: baseNow.addingTimeInterval(3600), changed: baseNow),
                ]
                : [:]
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1),
                facts: SyncFacts(revision: Int64(index + 1), access: access)
            )
        }
        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_pending_preserved",
                entryURL: URL(string: "https://calm.nuxie.app/b/brk_pending_preserved_entry")!,
                expiresAt: baseNow.addingTimeInterval(600)
            )
        }
        await webApi.setRedeemHandler { _, _ in
            grantBoth.set(true)
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_claim",
                entitlements: ["unrelated_addon": true]
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = ZeroSleepProvider()
        overrides.openExternalURL = { url in
            let opened = browser.record(url)
            browserOpened.fulfill()
            return opened
        }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")
        try await NuxieSDK.shared.syncForTesting()

        let waitingTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_pro_yearly")
            )
        }
        await fulfillment(of: [browserOpened], timeout: 5)

        // Unrelated claim only folds `unrelated_addon` into baseline, preserving `pro` detection.
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "UnrelatedAddon_0123456789abcdef")

        await NuxieSDK.shared.reconcilePendingBreakoutForTesting()
        let outcome = await waitingTask.value
        XCTAssertEqual(outcome, .completed)
    }

    func testPurchaseViaBreakoutCancelsMatchedWaiterWhenIdentitySwitchesDuringPostCommitRefresh() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let browserOpened = expectation(description: "Breakout browser opened")
        let triggerSwitchOnNextSync = LockedValueBox(false)

        await syncApi.setSyncHandler { request, index, resolvedId in
            if triggerSwitchOnNextSync.get() {
                triggerSwitchOnNextSync.set(false)
                NuxieSDK.shared.identify("user_bob")
            }
            return SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }
        await webApi.setPrepareHandler { _, _ in
            WebBreakoutSession(
                breakoutId: "brk_identity_switch",
                entryURL: URL(string: "https://calm.nuxie.app/b/brk_identity_switch_entry")!,
                expiresAt: baseNow.addingTimeInterval(600)
            )
        }
        await webApi.setRedeemHandler { _, _ in
            triggerSwitchOnNextSync.set(true)
            return WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "breakout_return",
                entitlements: ["pro": true],
                breakoutId: "brk_identity_switch"
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = ZeroSleepProvider()
        overrides.openExternalURL = { url in
            let opened = browser.record(url)
            browserOpened.fulfill()
            return opened
        }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)
        NuxieSDK.shared.identify("user_alice")
        try await NuxieSDK.shared.syncForTesting()

        let waitingTask = Task {
            await NuxieSDK.shared.purchaseViaBreakoutForTesting(
                WebBreakoutRequest(experienceId: "exp_paywall", productId: "price_pro_yearly")
            )
        }
        await fulfillment(of: [browserOpened], timeout: 5)

        _ = try await NuxieSDK.shared.redeemWebClaim(token: "MatchedSwitch_0123456789abcdef01")
        let outcome = await waitingTask.value
        XCTAssertEqual(outcome, .canceled)
    }
}

private final class LockedValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ next: T) {
        lock.withLock { value = next }
    }

    func modify<R>(_ transform: (inout T) -> R) -> R {
        lock.withLock { transform(&value) }
    }
}

private struct ZeroSleepProvider: SleepProviderProtocol {
    func sleep(for duration: TimeInterval) async throws {
        try Task.checkCancellation()
    }
}
