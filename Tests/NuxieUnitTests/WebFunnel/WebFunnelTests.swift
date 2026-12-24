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
        let request: WebSessionRequest
        let installId: UUID
        let distinctId: String
    }

    struct StatusCall: Sendable {
        let sessionId: String
        let distinctId: String?
    }

    var redeemCalls: [RedeemCall] = []
    var prepareCalls: [PrepareCall] = []
    var statusCalls: [StatusCall] = []
    var redeemHandler: (@Sendable (RedeemCall, Int) async throws -> WebClaimRedemptionResult)?
    var prepareHandler: (@Sendable (PrepareCall, Int) async throws -> WebSession)?
    var statusHandler: (@Sendable (StatusCall, Int) async throws -> WebSessionStatus)?

    func setRedeemHandler(
        _ handler: @escaping @Sendable (RedeemCall, Int) async throws -> WebClaimRedemptionResult
    ) {
        redeemHandler = handler
    }

    func setPrepareHandler(
        _ handler: @escaping @Sendable (PrepareCall, Int) async throws -> WebSession
    ) {
        prepareHandler = handler
    }

    func setStatusHandler(
        _ handler: @escaping @Sendable (StatusCall, Int) async throws -> WebSessionStatus
    ) {
        statusHandler = handler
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
            outcome: "merged",
            kind: "web_claim",
            personId: UUID().uuidString.lowercased(),
            verifiedEmail: "buyer@example.com",
            stripeCustomerId: "cus_test_123",
            entitlements: ["pro": true]
        )
    }

    func prepareWebSession(
        request: WebSessionRequest,
        installId: UUID,
        distinctId: String
    ) async throws -> WebSession {
        let call = PrepareCall(request: request, installId: installId, distinctId: distinctId)
        let index = prepareCalls.count
        prepareCalls.append(call)
        if let prepareHandler {
            return try await prepareHandler(call, index)
        }
        return WebSession(
            sessionId: "wss_default_\(index + 1)",
            sessionUrl: URL(string: "https://demo.nuxie.app/s/ws_token_0123456789abcdef_\(index + 1)")!,
            expiresAt: Date().addingTimeInterval(900),
            precreatedStripeSessionId: nil
        )
    }

    func getWebSessionStatus(
        sessionId: String,
        distinctId: String?
    ) async throws -> WebSessionStatus {
        let call = StatusCall(sessionId: sessionId, distinctId: distinctId)
        let index = statusCalls.count
        statusCalls.append(call)
        if let statusHandler {
            return try await statusHandler(call, index)
        }
        return WebSessionStatus(
            sessionId: sessionId,
            status: .opened,
            expiresAt: Date().addingTimeInterval(900)
        )
    }
}

@MainActor
private final class RecordingWebClaimDelegate: NuxieDelegate {
    var redeemedClaims: [WebClaimRedemptionResult] = []
    var failedClaims: [WebFunnelError] = []
    var featureChanges: [(String, FeatureAccess?, FeatureAccess)] = []

    func featureAccessDidChange(_ featureId: String, from oldValue: FeatureAccess?, to newValue: FeatureAccess) {
        featureChanges.append((featureId, oldValue, newValue))
    }

    func nuxie(_ sdk: NuxieSDK, didRedeemWebClaim result: WebClaimRedemptionResult) {
        redeemedClaims.append(result)
    }

    func nuxie(_ sdk: NuxieSDK, didFailWebClaim error: WebFunnelError) {
        failedClaims.append(error)
    }
}

private final class RecordingExperienceRunner: PrimerExperienceRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var capturedServices: PrimerExperienceServices?
    private var receivedReturns: [PrimerWebSurfaceReturn] = []

    var services: PrimerExperienceServices? {
        lock.withLock { capturedServices }
    }

    var webReturns: [PrimerWebSurfaceReturn] {
        lock.withLock { receivedReturns }
    }

    func begin(_ services: PrimerExperienceServices) async {
        lock.withLock { capturedServices = services }
    }

    @MainActor func personIs(_ person: UInt64) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    @MainActor func presence(here: Bool) {}
    func offer(_ event: PrimerEvent) async {}
    func end() async {}

    @MainActor func handleWebSurfaceReturn(_ webReturn: PrimerWebSurfaceReturn) async {
        lock.withLock { receivedReturns.append(webReturn) }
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

    private func makeConfig(
        apiKey: String = "pk_test_webfunnel",
        experiencesEnabled: Bool = false,
        runner: (any PrimerExperienceRunner)? = nil
    ) -> NuxieConfiguration {
        let config = NuxieConfiguration(apiKey: apiKey)
        config.environment = .development
        config.experiencesEnabled = experiencesEnabled
        config.nuxExperiences = runner
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true
        return config
    }

    // MARK: - URL Parsing & JSON Value Round-Trip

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
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/s/\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/paywall/annual")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "javascript:alert(1)?nuxie_claim=\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "file:///tmp/x?nuxie_claim=\(validToken)")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://myapp.onelink.me/AbCd?deep_link_sub1=winter.campaign.2026")!))
        XCTAssertNil(WebClaimURLParser.extractToken(from: URL(string: "https://calm.nuxie.app/r/token+with+plus_12345")!))
        XCTAssertNil(WebClaimURLParser.validateToken(String(repeating: "a", count: 257)))
        XCTAssertNil(WebClaimURLParser.validateToken("token with spaces 123456"))

        XCTAssertTrue(WebClaimURLParser.isSafeWebDestination(URL(string: "https://calm.nuxie.app/s/ws_abc")!))
        XCTAssertTrue(WebClaimURLParser.isSafeWebDestination(URL(string: "http://localhost:8083/s/ws_abc")!))
        XCTAssertFalse(WebClaimURLParser.isSafeWebDestination(URL(string: "http://example.com/s/ws_abc")!))
        XCTAssertFalse(WebClaimURLParser.isSafeWebDestination(URL(string: "https://user:pass@calm.nuxie.app/s/ws_abc")!))
    }

    func testWebJSONValueRoundTripsNestedJSONLosslessly() throws {
        let original: [String: WebJSONValue] = [
            "plan": .string("annual"),
            "paid": .bool(true),
            "streak": .int(14),
            "discount": .double(0.25),
            "coupon": .null,
            "tags": .array([.string("vip"), .int(2), .bool(false)]),
            "nested": .object(["tier": .string("pro"), "seats": .int(5)]),
        ]
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([String: WebJSONValue].self, from: encoded)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(WebJSONValue.encodeJSONObject([:]), "")
        XCTAssertTrue(WebJSONValue.encodeJSONObject(["paid": .bool(true)]).contains("\"paid\":true"))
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
                    "outcome": "same_person",
                    "kind": "web_session_return",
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
                    "customer_properties": [
                        "goal": "sleep",
                        "streak": 7,
                    ],
                    "web_context": [
                        "experience_id": "exp_onboarding",
                        "product_id": "prod_annual",
                        "return_screen": "done",
                        "quiz_answers": ["goal": "sleep", "streak": 7, "coach": true],
                        "attribution": ["utm_source": "tiktok", "utm_campaign": "q4"],
                    ],
                    "authored_experience_id": "aexp_upgrade",
                    "return_route": "done",
                    "return_params": ["tier": "annual"],
                    "return_mode": "replace",
                    "persisted_state": [
                        "paid": true,
                        "selected_plan": "annual",
                        "coupon": NSNull(),
                    ],
                    "session_id": "wss_abc123",
                    "cancelled": false,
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
        XCTAssertEqual(result.outcome, "same_person")
        XCTAssertEqual(result.kind, "web_session_return")
        XCTAssertTrue(result.isWebSessionReturn)
        XCTAssertEqual(result.personId, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(result.verifiedEmail, "alex@example.com")
        XCTAssertEqual(result.stripeCustomerId, "cus_live_999")
        XCTAssertEqual(result.entitlements, ["pro": true])
        XCTAssertEqual(result.features["pro"]?.active, true)
        XCTAssertEqual(result.features["pro"]?.unlimited, true)
        XCTAssertNotNil(result.features["pro"]?.endsAt)
        XCTAssertEqual(result.features["credits"]?.balance, 250)
        XCTAssertEqual(result.customerProperties["goal"], .string("sleep"))
        XCTAssertEqual(result.customerProperties["streak"], .int(7))
        XCTAssertEqual(result.webContext?.experienceId, "exp_onboarding")
        XCTAssertEqual(result.webContext?.productId, "prod_annual")
        XCTAssertEqual(result.webContext?.returnScreen, "done")
        XCTAssertEqual(result.webContext?.quizAnswers["goal"], .string("sleep"))
        XCTAssertEqual(result.webContext?.quizAnswers["streak"], .int(7))
        XCTAssertEqual(result.webContext?.quizAnswers["coach"], .bool(true))
        XCTAssertEqual(result.webContext?.attribution["utm_source"], "tiktok")
        XCTAssertEqual(result.authoredExperienceId, "aexp_upgrade")
        XCTAssertEqual(result.returnRoute, "done")
        XCTAssertEqual(result.returnParams, ["tier": "annual"])
        XCTAssertEqual(result.returnMode, .replace)
        XCTAssertEqual(result.persistedState?["paid"], .bool(true))
        XCTAssertEqual(result.persistedState?["selected_plan"], .string("annual"))
        XCTAssertEqual(result.persistedState?["coupon"], .null)
        XCTAssertEqual(result.sessionId, "wss_abc123")
        XCTAssertFalse(result.cancelled)
    }

    func testWebFunnelApiPrepareAndStatusWireFormatAndErrorMapping() async throws {
        let apiURL = URL(string: "https://api.nuxie.test")!
        let installId = UUID()
        let capturedLock = NSLock()
        var capturedPrepareBody: [String: Any] = [:]
        var capturedStatusQuery: String?

        StubURLProtocol.register(
            matcher: { $0.url?.path == "/v1/web/sessions/prepare" && $0.httpMethod == "POST" },
            handler: { request in
                let json = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                capturedLock.withLock { capturedPrepareBody = json }
                let payload: [String: Any] = [
                    "object": "web_surface_session",
                    "session_id": "wss_987",
                    "session_url": "https://calm.nuxie.app/s/ws_entryToken_0123456789abcdef",
                    "expires_at": "2027-01-15T12:15:00.000Z",
                    "precreated_stripe_session_id": "cs_test_pre_1",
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

        StubURLProtocol.register(
            matcher: { $0.url?.path == "/v1/web/sessions/wss_987/status" && $0.httpMethod == "GET" },
            handler: { request in
                capturedLock.withLock { capturedStatusQuery = request.url?.query }
                let payload: [String: Any] = [
                    "object": "web_surface_session_status",
                    "session_id": "wss_987",
                    "status": "completed",
                    "authored_experience_id": "aexp_paywall",
                    "target_route": "checkout",
                    "return_route": "done",
                    "return_params": ["tier": "annual"],
                    "return_mode": "push",
                    "persisted_state": ["paid": true, "plan": "annual"],
                    "claim_token": "ClaimFromStatus_0123456789abcdef",
                    "completed_at": "2027-01-15T12:05:00.000Z",
                    "expires_at": "2027-01-15T12:15:00.000Z",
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
            apiKey: "pk_test_sessions",
            baseURL: apiURL,
            urlSession: makeStubURLSession()
        )
        let session = try await api.prepareWebSession(
            request: WebSessionRequest(
                authoredExperienceId: "aexp_paywall",
                experienceId: "exp_paywall",
                experienceVersionId: "ver_3",
                targetRoute: "checkout",
                targetParams: ["plan": "annual"],
                targetQuery: "promo=winter",
                persistedState: ["step": .int(2), "annual": .bool(true)],
                productId: "prod_pro_yearly",
                locale: "en-US",
                customerEmail: "buyer@example.com"
            ),
            installId: installId,
            distinctId: "user_99"
        )

        capturedLock.withLock {
            XCTAssertNil(capturedPrepareBody["key"])
            XCTAssertEqual(capturedPrepareBody["distinct_id"] as? String, "user_99")
            XCTAssertEqual(capturedPrepareBody["install_id"] as? String, installId.uuidString.lowercased())
            XCTAssertEqual(capturedPrepareBody["authored_experience_id"] as? String, "aexp_paywall")
            XCTAssertEqual(capturedPrepareBody["experience_id"] as? String, "exp_paywall")
            XCTAssertEqual(capturedPrepareBody["experience_version_id"] as? String, "ver_3")
            XCTAssertEqual(capturedPrepareBody["target_route"] as? String, "checkout")
            XCTAssertEqual(capturedPrepareBody["target_params"] as? [String: String], ["plan": "annual"])
            XCTAssertEqual(capturedPrepareBody["target_query"] as? String, "promo=winter")
            XCTAssertEqual(capturedPrepareBody["product_id"] as? String, "prod_pro_yearly")
            XCTAssertEqual(capturedPrepareBody["locale"] as? String, "en-US")
            XCTAssertEqual(capturedPrepareBody["customer_email"] as? String, "buyer@example.com")
            let state = capturedPrepareBody["persisted_state"] as? [String: Any]
            XCTAssertEqual(state?["step"] as? Int, 2)
            XCTAssertEqual(state?["annual"] as? Bool, true)
        }
        XCTAssertEqual(session.sessionId, "wss_987")
        XCTAssertEqual(session.sessionUrl.absoluteString, "https://calm.nuxie.app/s/ws_entryToken_0123456789abcdef")
        XCTAssertEqual(session.precreatedStripeSessionId, "cs_test_pre_1")

        let status = try await api.getWebSessionStatus(sessionId: "wss_987", distinctId: "buyer+annual@example.com")
        capturedLock.withLock {
            XCTAssertEqual(capturedStatusQuery, "distinct_id=buyer%2Bannual%40example.com")
        }
        XCTAssertEqual(status.sessionId, "wss_987")
        XCTAssertEqual(status.status, .completed)
        XCTAssertEqual(status.authoredExperienceId, "aexp_paywall")
        XCTAssertEqual(status.targetRoute, "checkout")
        XCTAssertEqual(status.returnRoute, "done")
        XCTAssertEqual(status.returnParams, ["tier": "annual"])
        XCTAssertEqual(status.returnMode, .push)
        XCTAssertEqual(status.persistedState?["paid"], .bool(true))
        XCTAssertEqual(status.persistedState?["plan"], .string("annual"))
        XCTAssertEqual(status.claimToken, "ClaimFromStatus_0123456789abcdef")
        XCTAssertNotNil(status.completedAt)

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

    func testHandleWebClaimURLSyncsRedeemsRefreshesDispatchesRunnerAndNotifiesDelegate() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let callOrder = LockedOrderRecorder()
        let runner = RecordingExperienceRunner()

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
                outcome: "merged",
                kind: "web_session_return",
                personId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                verifiedEmail: "pro@example.com",
                stripeCustomerId: "cus_pro",
                entitlements: ["pro": true],
                customerProperties: ["goal": .string("focus")],
                webContext: WebClaimContext(
                    experienceId: "exp_quiz",
                    quizAnswers: ["goal": .string("focus")]
                ),
                authoredExperienceId: "aexp_quiz",
                returnRoute: "welcome",
                returnParams: ["plan": "annual"],
                returnMode: .replace,
                persistedState: ["paid": .bool(true), "goal": .string("focus")],
                sessionId: "wss_return_1",
                cancelled: false
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock

        let delegate = await MainActor.run { RecordingWebClaimDelegate() }
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(
            with: makeConfig(experiencesEnabled: true, runner: runner),
            overrides: overrides
        )
        NuxieSDK.shared.identify("user_alice")

        // Non-claim URL returns nil without hitting network.
        let ignored = try await NuxieSDK.shared.handleWebClaimURL(URL(string: "https://calm.nuxie.app/pricing")!)
        XCTAssertNil(ignored)
        let syncsBefore = await syncApi.syncCount()
        XCTAssertEqual(syncsBefore, 0)

        // redeemWebClaim(url:) throws invalid_url for non-claim URLs.
        do {
            _ = try await NuxieSDK.shared.redeemWebClaim(url: URL(string: "https://calm.nuxie.app/pricing")!)
            XCTFail("Expected invalid_url")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "invalid_url")
        }

        let claimURL = URL(string: "https://calm.nuxie.app/r/ClaimToken_0123456789abcdef_Alice")!
        let deepLinkResult = try await NuxieSDK.shared.handleDeepLink(claimURL)
        guard case .webClaim(let result) = deepLinkResult else {
            return XCTFail("Expected .webClaim result from handleDeepLink, got \(String(describing: deepLinkResult))")
        }
        XCTAssertEqual(result.status, "redeemed")
        XCTAssertTrue(result.isWebSessionReturn)
        XCTAssertEqual(result.verifiedEmail, "pro@example.com")
        XCTAssertEqual(result.returnRoute, "welcome")
        XCTAssertEqual(result.returnParams, ["plan": "annual"])
        XCTAssertEqual(result.returnMode, .replace)
        XCTAssertEqual(result.persistedState?["paid"], .bool(true))
        XCTAssertEqual(result.sessionId, "wss_return_1")

        XCTAssertEqual(callOrder.values, ["sync:0", "redeem:user_alice", "sync:1"])

        let proAccess = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(proAccess.allowed)

        let delegateClaims = await MainActor.run { delegate.redeemedClaims }
        XCTAssertEqual(delegateClaims.count, 1)
        XCTAssertEqual(delegateClaims.first?.sessionId, "wss_return_1")

        let returns = runner.webReturns
        XCTAssertEqual(returns.count, 1)
        XCTAssertEqual(returns.first?.sessionId, "wss_return_1")
        XCTAssertEqual(returns.first?.authoredExperienceId, "aexp_quiz")
        XCTAssertEqual(returns.first?.returnRoute, "welcome")
        XCTAssertEqual(returns.first?.returnParams, ["plan": "annual"])
        XCTAssertEqual(returns.first?.returnMode, .replace)
        XCTAssertEqual(returns.first?.persistedState["paid"], .bool(true))
        XCTAssertEqual(returns.first?.cancelled, false)
    }

    func testRedeemWebClaimRetriesInProgressNotifiesFailureDelegateAndSurvivesPostRefreshFailure() async throws {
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

        await webApi.setRedeemHandler { call, attempt in
            if call.token == "BadTokenFail_0123456789abcdef" {
                throw WebFunnelError(
                    code: "claim_not_found",
                    message: "Token not found",
                    statusCode: 404,
                    isRetryable: false
                )
            }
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
                outcome: "purchase_moved",
                kind: "web_claim",
                entitlements: ["pro": true]
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = sleep

        let delegate = await MainActor.run { RecordingWebClaimDelegate() }
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)

        let result = try await NuxieSDK.shared.redeemWebClaim(token: "RetryToken_0123456789abcdef")
        XCTAssertEqual(result.outcome, "purchase_moved")
        let attempts = await webApi.redeemCalls.count
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(sleep.sleepCalls.map(\.duration), [2.0])

        // Permanent failure notifies delegate.didFailWebClaim.
        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }
        do {
            _ = try await NuxieSDK.shared.redeemWebClaim(token: "BadTokenFail_0123456789abcdef")
            XCTFail("Expected claim_not_found")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "claim_not_found")
        }
        let failures = await MainActor.run { delegate.failedClaims }
        XCTAssertEqual(failures.map(\.code), ["claim_not_found"])
    }

    func testPrepareWebSessionPrestagesSingleUseSessionAndValidatesRequest() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()

        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }

        await webApi.setPrepareHandler { _, index in
            WebSession(
                sessionId: "wss_pre_\(index + 1)",
                sessionUrl: URL(string: "https://calm.nuxie.app/s/ws_pre_\(index + 1)")!,
                expiresAt: baseNow.addingTimeInterval(900),
                precreatedStripeSessionId: "cs_pre_\(index + 1)"
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.openExternalURL = { url in browser.record(url) }

        try NuxieSDK.shared.setup(with: makeConfig(), overrides: overrides)

        // Validation: neither targetRoute nor productId fails fast.
        do {
            _ = try await NuxieSDK.shared.prepareWebSession(WebSessionRequest())
            XCTFail("Expected invalid_request")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "invalid_request")
        }

        // Validation: targetRoute without experienceId or authoredExperienceId fails fast.
        do {
            _ = try await NuxieSDK.shared.prepareWebSession(WebSessionRequest(targetRoute: "checkout"))
            XCTFail("Expected invalid_request")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "invalid_request")
        }

        let request = WebSessionRequest(
            authoredExperienceId: "aexp_paywall",
            targetRoute: "checkout",
            targetParams: ["plan": "annual"],
            persistedState: ["plan": .string("annual")],
            locale: "en-US"
        )

        // Pre-staging prepares once.
        let prepared = try await NuxieSDK.shared.prepareWebSession(request)
        XCTAssertEqual(prepared.sessionId, "wss_pre_1")
        let countAfterPrepare = await webApi.prepareCalls.count
        XCTAssertEqual(countAfterPrepare, 1)

        // openWebSession(request) consumes the matching pre-staged session with 0 extra prepare calls.
        let openedFirst = try await NuxieSDK.shared.openWebSession(request)
        XCTAssertEqual(openedFirst.sessionId, "wss_pre_1")
        let countAfterFirstOpen = await webApi.prepareCalls.count
        XCTAssertEqual(countAfterFirstOpen, 1)
        XCTAssertEqual(browser.openedURLs.map(\.absoluteString), ["https://calm.nuxie.app/s/ws_pre_1"])

        // Second openWebSession(request) prepares a fresh single-use session.
        let openedSecond = try await NuxieSDK.shared.openWebSession(request)
        XCTAssertEqual(openedSecond.sessionId, "wss_pre_2")
        let countAfterSecondOpen = await webApi.prepareCalls.count
        XCTAssertEqual(countAfterSecondOpen, 2)
        XCTAssertEqual(browser.openedURLs.map(\.absoluteString), [
            "https://calm.nuxie.app/s/ws_pre_1",
            "https://calm.nuxie.app/s/ws_pre_2",
        ])

        // Expired session cannot be opened.
        let expired = WebSession(
            sessionId: "wss_old",
            sessionUrl: URL(string: "https://calm.nuxie.app/s/ws_old")!,
            expiresAt: baseNow.addingTimeInterval(-1)
        )
        do {
            try await NuxieSDK.shared.openWebSession(expired)
            XCTFail("Expected web_session_expired")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "web_session_expired")
            XCTAssertEqual(error.statusCode, 410)
        }

        // Browser launch failure surfaces browser_launch_failed.
        browser.result = false
        do {
            try await NuxieSDK.shared.openWebSession(openedSecond)
            XCTFail("Expected browser_launch_failed")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "browser_launch_failed")
        }
    }

    func testReconcilePendingWebSessionPollsStatusRedeemsClaimAndResumesRunner() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let runner = RecordingExperienceRunner()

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

        await webApi.setPrepareHandler { _, _ in
            WebSession(
                sessionId: "wss_reconcile_1",
                sessionUrl: URL(string: "https://calm.nuxie.app/s/ws_reconcile_1")!,
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        await webApi.setStatusHandler { call, _ in
            WebSessionStatus(
                sessionId: call.sessionId,
                status: .completed,
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout",
                returnRoute: "done",
                returnParams: ["plan": "annual"],
                returnMode: .replace,
                persistedState: ["paid": .bool(true)],
                claimToken: "ReconcileClaim_0123456789abcdef",
                completedAt: baseNow.addingTimeInterval(30),
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_session_return",
                entitlements: ["pro": true],
                authoredExperienceId: "aexp_upgrade",
                returnRoute: "done",
                returnParams: ["plan": "annual"],
                returnMode: .replace,
                persistedState: ["paid": .bool(true)],
                sessionId: "wss_reconcile_1",
                cancelled: false
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.openExternalURL = { url in browser.record(url) }

        let delegate = await MainActor.run { RecordingWebClaimDelegate() }
        NuxieSDK.shared.delegate = delegate
        try NuxieSDK.shared.setup(
            with: makeConfig(experiencesEnabled: true, runner: runner),
            overrides: overrides
        )
        NuxieSDK.shared.identify("user_alice")

        // Open web session via PrimerExperienceServices.webSurface (simulating OpenWebSurface).
        let session = try await NuxieSDK.shared.openWebSession(
            WebSessionRequest(
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout",
                persistedState: ["plan": .string("annual")]
            )
        )
        XCTAssertEqual(session.sessionId, "wss_reconcile_1")

        // Public getWebSessionStatus works directly.
        let directStatus = try await NuxieSDK.shared.getWebSessionStatus(sessionId: "wss_reconcile_1")
        XCTAssertEqual(directStatus.status, .completed)

        // Foreground reconciliation polls status, redeems claim_token, unlocks pro, resumes runner.
        await NuxieSDK.shared.reconcilePendingWebSession()

        let pro = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(pro.allowed)
        let redeemCount = await webApi.redeemCalls.count
        XCTAssertEqual(redeemCount, 1)
        XCTAssertEqual(runner.webReturns.count, 1)
        XCTAssertEqual(runner.webReturns.first?.returnRoute, "done")
        XCTAssertEqual(runner.webReturns.first?.cancelled, false)
        let delegateCount = await MainActor.run { delegate.redeemedClaims.count }
        XCTAssertEqual(delegateCount, 1)

        // Once reconciled & cleared, a subsequent reconcile does not poll status again.
        let statusCountBefore = await webApi.statusCalls.count
        await NuxieSDK.shared.reconcilePendingWebSession()
        let statusCountAfter = await webApi.statusCalls.count
        XCTAssertEqual(statusCountAfter, statusCountBefore)
    }

    func testReconcilePendingWebSessionCancelsWaitingExperienceOnManualReturnAndCancelledStatus() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let runner = RecordingExperienceRunner()
        let statusState = LockedValueBox<WebSessionLifecycleStatus>(.opened)

        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }

        await webApi.setPrepareHandler { _, index in
            WebSession(
                sessionId: "wss_manual_\(index + 1)",
                sessionUrl: URL(string: "https://calm.nuxie.app/s/ws_manual_\(index + 1)")!,
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        await webApi.setStatusHandler { call, _ in
            let current = statusState.get()
            return WebSessionStatus(
                sessionId: call.sessionId,
                status: current,
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout",
                claimToken: current == .completed ? "DelayedClaim_0123456789abcdef" : nil,
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_session_return",
                entitlements: ["pro": true],
                authoredExperienceId: "aexp_upgrade",
                sessionId: "wss_manual_1",
                cancelled: false
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.openExternalURL = { url in browser.record(url) }

        try NuxieSDK.shared.setup(
            with: makeConfig(experiencesEnabled: true, runner: runner),
            overrides: overrides
        )
        NuxieSDK.shared.identify("user_alice")
        // Wait for startup runner begin(_:) so `runner.services?.webSurface` is available.
        for _ in 0..<50 where runner.services == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let webSurface = try XCTUnwrap(runner.services?.webSurface)

        // Open via native Experience runner (`fromExperience: true`).
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout"
            ),
            expectedPersonGeneration: 1
        )

        // Case 1: User returns manually while session is still `.opened`:
        // unlocks waiting native Experience with `cancelled: true`, while keeping passive tracking.
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.count, 1)
        XCTAssertEqual(runner.webReturns.first?.sessionId, "wss_manual_1")
        XCTAssertEqual(runner.webReturns.first?.cancelled, true)

        // Delayed completion settles on a subsequent foreground return -> passive tracking still redeems!
        statusState.set(.completed)
        await NuxieSDK.shared.reconcilePendingWebSession()
        let redeemCount = await webApi.redeemCalls.count
        XCTAssertEqual(redeemCount, 1)

        // Case 2: Explicit `.cancelled` status cancels waiting Experience and clears pending session.
        statusState.set(.cancelled)
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout"
            ),
            expectedPersonGeneration: 1
        )
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.last?.sessionId, "wss_manual_2")
        XCTAssertEqual(runner.webReturns.last?.cancelled, true)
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

    func testWebSessionRejectsStaleIdentityUsesServerClockAndPreservesUnrelatedPendingSession() async throws {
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

        let sessionUrl = URL(string: "https://calm.nuxie.app/s/skewedClock_0123456789abcdef")!
        await webApi.setPrepareHandler { _, _ in
            WebSession(
                sessionId: "wss_current",
                sessionUrl: sessionUrl,
                // 15 minutes after serverNow, which is 15 minutes before skewedDeviceClock.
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
        let aliceSession = try await NuxieSDK.shared.prepareWebSession(
            WebSessionRequest(experienceId: "exp_paywall", targetRoute: "checkout")
        )
        try await NuxieSDK.shared.openWebSession(aliceSession)
        XCTAssertEqual(browser.openedURLs, [sessionUrl])

        // A delayed return for an older session ID must NOT clear the active `wss_current` pending session.
        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_session_return",
                sessionId: "wss_older_unrelated"
            )
        }
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "OlderSessionToken_0123456789abc")
        let statusCallsBefore = await webApi.statusCalls.count
        await NuxieSDK.shared.reconcilePendingWebSession()
        let statusCallsAfter = await webApi.statusCalls.count
        XCTAssertEqual(statusCallsAfter, statusCallsBefore + 1)

        // Switching accounts rejects opening Alice's prepared session.
        NuxieSDK.shared.identify("user_bob")
        do {
            try await NuxieSDK.shared.openWebSession(aliceSession)
            XCTFail("Expected web_session_identity_mismatch after switching accounts")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "web_session_identity_mismatch")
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
            _ = try await NuxieSDK.shared.prepareWebSession(
                WebSessionRequest(experienceId: "exp_paywall", productId: "prod_annual")
            )
            XCTFail("Expected install_tombstoned")
        } catch let error as WebFunnelError {
            XCTAssertEqual(error.code, "install_tombstoned")
            XCTAssertEqual(error.statusCode, 410)
            XCTAssertFalse(error.isRetryable)
        }
    }

    func testAnonymousSignInAndOfflineForegroundFailureUnblockWaitingExperience() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = MockDateProvider(initialDate: baseNow)
        let sleep = MockSleepProvider()
        sleep.shouldCompleteImmediately = true
        let syncApi = WebFunnelMockSyncApi()
        let webApi = MockWebFunnelApi()
        let browser = LockedURLRecorder()
        let runner = RecordingExperienceRunner()

        await syncApi.setSyncHandler { request, index, resolvedId in
            SyncResponse(
                taken: request.items.last?.n ?? 0,
                now: baseNow,
                id: resolvedId,
                heard: baseNow,
                revision: Int64(index + 1)
            )
        }
        await webApi.setPrepareHandler { _, index in
            WebSession(
                sessionId: "wss_guard_\(index + 1)",
                sessionUrl: URL(string: "https://calm.nuxie.app/s/ws_guard_\(index + 1)")!,
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }

        var overrides = NuxieCoreOverrides()
        overrides.api = syncApi
        overrides.webFunnelApi = webApi
        overrides.dateProvider = clock
        overrides.sleepProvider = sleep
        overrides.openExternalURL = { url in browser.record(url) }

        try NuxieSDK.shared.setup(
            with: makeConfig(experiencesEnabled: true, runner: runner),
            overrides: overrides
        )
        for _ in 0..<50 where runner.services == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let webSurface = try XCTUnwrap(runner.services?.webSurface)

        let initialGeneration = await MainActor.run {
            NuxieSDK.shared.features.snapshot.identityGeneration
        }

        // 1. Anonymous user opens a web surface, then signs in (same personGeneration):
        // handleIdentityChanged cancels the waiting native experience so it never hangs.
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(authoredExperienceId: "aexp_upgrade", targetRoute: "checkout"),
            expectedPersonGeneration: initialGeneration
        )
        NuxieSDK.shared.identify("user_alice")
        // Wait for queued facade identify operation to finish.
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.count, 1)
        XCTAssertEqual(runner.webReturns.first?.sessionId, "wss_guard_1")
        XCTAssertEqual(runner.webReturns.first?.cancelled, true)

        // 2. Offline / timeout status check retries once and then unblocks waiting experience
        // while keeping passive reconciliation armed for a later foreground return.
        await webApi.setStatusHandler { _, _ in
            throw WebFunnelError(
                code: "timeout",
                message: "Timed out",
                isRetryable: true
            )
        }
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(authoredExperienceId: "aexp_upgrade", targetRoute: "checkout"),
            expectedPersonGeneration: initialGeneration
        )
        // A stale claim with a different explicit sessionId and matching authoredExperienceId
        // must NOT clear the active `wss_guard_2` pending session.
        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_session_return",
                authoredExperienceId: "aexp_upgrade",
                sessionId: "wss_older_stale"
            )
        }
        _ = try await NuxieSDK.shared.redeemWebClaim(token: "StaleExplicitId_0123456789abcdef")

        await NuxieSDK.shared.reconcilePendingWebSession()
        let statusAttemptsAfterOffline = await webApi.statusCalls.count
        XCTAssertEqual(statusAttemptsAfterOffline, 2, "Expected initial attempt + 1 bounded retry")
        XCTAssertEqual(runner.webReturns.last?.sessionId, "wss_guard_2")
        XCTAssertEqual(runner.webReturns.last?.cancelled, true)

        // 3. claim_already_redeemed while this reconciliation still owns the waiting session
        // settles the runner via the completed status return route.
        await webApi.setStatusHandler { call, _ in
            WebSessionStatus(
                sessionId: call.sessionId,
                status: .completed,
                authoredExperienceId: "aexp_upgrade",
                targetRoute: "checkout",
                returnRoute: "done",
                returnParams: ["plan": "annual"],
                returnMode: .replace,
                persistedState: ["paid": .bool(true)],
                claimToken: "AlreadyUsedToken_0123456789abcdef",
                completedAt: baseNow.addingTimeInterval(20),
                expiresAt: baseNow.addingTimeInterval(900)
            )
        }
        await webApi.setRedeemHandler { _, _ in
            throw WebFunnelError(
                code: "claim_already_redeemed",
                message: "Claim already redeemed",
                statusCode: 409,
                isRetryable: false
            )
        }
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(authoredExperienceId: "aexp_upgrade", targetRoute: "checkout"),
            expectedPersonGeneration: initialGeneration
        )
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.last?.sessionId, "wss_guard_3")
        XCTAssertEqual(runner.webReturns.last?.returnRoute, "done")
        XCTAssertEqual(runner.webReturns.last?.cancelled, false)

        // 4. Exhausted retryable claim failure during foreground reconciliation releases the
        // waiting native experience while keeping passive reconciliation armed.
        await webApi.setRedeemHandler { _, _ in
            throw WebFunnelError(
                code: "service_unavailable",
                message: "Temporary outage",
                statusCode: 503,
                isRetryable: true
            )
        }
        _ = try await webSurface.openWebSurfaceSession(
            WebSessionRequest(authoredExperienceId: "aexp_upgrade", targetRoute: "checkout"),
            expectedPersonGeneration: initialGeneration
        )
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.last?.sessionId, "wss_guard_4")
        XCTAssertEqual(runner.webReturns.last?.cancelled, true)

        // A later foreground succeeds once the outage clears because passive tracking stayed armed.
        await webApi.setRedeemHandler { _, _ in
            WebClaimRedemptionResult(
                status: "redeemed",
                outcome: "same_person",
                kind: "web_session_return",
                entitlements: ["pro": true],
                authoredExperienceId: "aexp_upgrade",
                returnRoute: "done",
                returnMode: .replace,
                sessionId: "wss_guard_4",
                cancelled: false
            )
        }
        await NuxieSDK.shared.reconcilePendingWebSession()
        XCTAssertEqual(runner.webReturns.last?.sessionId, "wss_guard_4")
        XCTAssertEqual(runner.webReturns.last?.returnRoute, "done")
        XCTAssertEqual(runner.webReturns.last?.cancelled, false)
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
}
