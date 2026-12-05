import Foundation
import StoreKit
import Quick
import Nimble
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

private final class RecordingPurchaseExperienceViewController: MockExperienceViewController {
    private(set) var emittedSystemEvents: [(name: String, properties: [String: Any])] = []
    private(set) var requestedDismissalReasons: [CloseReason] = []

    override func emitSystemEvent(_ name: String, properties: [String: Any]) {
        emittedSystemEvents.append((name, properties))
    }

    override func performDismiss(reason: CloseReason = .userDismissed) {
        requestedDismissalReasons.append(reason)
    }
}

private final class RecordingTransactionEventSink: SystemEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(name: String, properties: [String: Any]?)] = []
    private var routedCaptures = 0
    private var captureOnlyCaptures = 0
    private var capturedEventIds: [String] = []

    func emit(_ name: String, properties: [String: Any]?) {
        lock.lock()
        storage.append((name, properties))
        lock.unlock()
    }

    func capture(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        lock.withLock {
            routedCaptures += 1
            capturedEventIds.append(request.eventId)
            storage.append((request.name, request.properties))
        }
        return true
    }

    func captureOnly(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        lock.withLock {
            captureOnlyCaptures += 1
            storage.append((request.name, request.properties))
        }
        return true
    }

    var events: [(name: String, properties: [String: Any]?)] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var routedCaptureCount: Int { lock.withLock { routedCaptures } }
    var captureOnlyCount: Int { lock.withLock { captureOnlyCaptures } }
    var routedEventIds: [String] { lock.withLock { capturedEventIds } }
}

private actor RecordingIntroEligibilityTokenProvider:
    IntroEligibilityTokenProviding
{
    private var token: String?
    private var fails = false
    private var recorded: [IntroEligibilityTokenRequest] = []

    init(token: String? = nil) { self.token = token }

    func setToken(_ token: String?) { self.token = token }
    func setFailure(_ fails: Bool) { self.fails = fails }

    func token(for request: IntroEligibilityTokenRequest) async throws -> String? {
        recorded.append(request)
        if fails { throw StoreKitError.networkUnavailable }
        return token
    }

    func requests() -> [IntroEligibilityTokenRequest] { recorded }
}

private struct AppStoreIntroEligibilityFixture: Decodable {
    struct Case: Decodable {
        struct Action: Decodable {
            struct Expectation: Decodable {
                let hasIntroductoryOffer: Bool
                let hasFreeTrial: Bool
                let trialLabel: String
                let purchaseEligibilityOverride: Bool
                let tokenRequests: Int
            }
            let subscriptionGroupStates: [String]
            let expect: Expectation
        }
        let name: String
        let introEligibility: AppStorePlacementOptions.IntroEligibility
        let authorizationAvailable: Bool
        let eligibleForIntroOffer: Bool
        let actions: [Action]
    }
    let suite: String
    let version: Int
    let owner: String
    let platform: String
    let cases: [Case]
}

private actor MockNuxieTestStore: NuxieTestStorePurchasing {
    var purchaseCalls = 0
    var restoreCalls = 0
    var purchaseDistinctIds: [String] = []
    var restoreDistinctIds: [String] = []
    var purchaseResponse = NuxieTestStorePurchaseResponse(
        result: .purchased(nil),
        transactionId: "test-transaction"
    )
    var restoreResponse = NuxieTestStoreRestoreResponse(result: .noPurchases)

    func setRestoreResponse(_ response: NuxieTestStoreRestoreResponse) {
        restoreResponse = response
    }

    func setPurchaseResponse(_ response: NuxieTestStorePurchaseResponse) {
        purchaseResponse = response
    }

    func purchase(
        product _: StoreProduct,
        distinctId: String
    ) async -> NuxieTestStorePurchaseResponse {
        purchaseCalls += 1
        purchaseDistinctIds.append(distinctId)
        return purchaseResponse
    }

    func restorePurchases(distinctId: String) async -> NuxieTestStoreRestoreResponse {
        restoreCalls += 1
        restoreDistinctIds.append(distinctId)
        return restoreResponse
    }
}

private actor RecordingFeatureService: FeatureServiceProtocol {
    private(set) var purchaseUpdateCount = 0
    private(set) var purchaseUpdates: [(featureIds: [String], distinctId: String)] = []

    func getCached(featureId: String, entityId: String?) async -> FeatureAccess? { nil }
    func getAllCached() async -> [String: FeatureAccess] { [:] }
    func check(
        featureId: String,
        requiredBalance: Double?,
        entityId: String?
    ) async throws -> FeatureCheckResult {
        throw NuxieNetworkError.invalidResponse
    }
    func checkWithCache(
        featureId: String,
        requiredBalance: Double?,
        entityId: String?,
        forceRefresh: Bool
    ) async throws -> FeatureAccess {
        .notFound
    }
    func clearCache() async {}
    func handleUserChange(from oldDistinctId: String, to newDistinctId: String) async {}
    func syncFeatureInfo() async {}
    func updateFromPurchase(
        _ features: [PurchaseFeature],
        distinctId: String
    ) async {
        purchaseUpdateCount += 1
        purchaseUpdates.append((features.map(\.id), distinctId))
    }
}

private actor SuspendedNativePurchaseAdapter: NativeStoreKitPurchasing {
    private var product: StoreProduct?
    private var continuation: CheckedContinuation<NativePurchaseResult, Never>?
    private var result: NativePurchaseResult?
    private var arrivals: [UUID: CheckedContinuation<StoreProduct?, Never>] = [:]

    func purchase(product: StoreProduct) async -> NativePurchaseResult {
        self.product = product
        let waiting = arrivals
        arrivals.removeAll()
        waiting.values.forEach { $0.resume(returning: product) }
        if let result { return result }
        return await withCheckedContinuation { continuation = $0 }
    }

    func restorePurchases() async -> NativeRestoreResult { .noPurchases }

    func heldOriginalTransactionIds(productId: String) async -> Set<String> { [] }

    /// The product the purchase brought to StoreKit, the moment it arrives,
    /// or nil when it has not arrived within `seconds`.
    func receivedProduct(within seconds: UInt64) async -> StoreProduct? {
        if let product { return product }
        let arrival = UUID()
        return await withCheckedContinuation { continuation in
            arrivals[arrival] = continuation
            Task {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                await self.giveUp(on: arrival)
            }
        }
    }

    private func giveUp(on arrival: UUID) {
        arrivals.removeValue(forKey: arrival)?.resume(returning: nil)
    }

    /// Settles the purchase now, or the moment it arrives.
    func complete(_ result: NativePurchaseResult) {
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private final class PendingTransitionFailureStore:
    PendingPurchaseStoreProtocol,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var entries: [String: PendingPurchaseRecord] = [:]

    func load() -> StoreReadResult<[String: PendingPurchaseRecord]> {
        lock.withLock { .value(entries) }
    }

    func save(_ entries: [String: PendingPurchaseRecord]) -> Bool {
        lock.withLock {
            if entries.values.contains(where: { $0.state == .pending }) {
                return false
            }
            self.entries = entries
            return true
        }
    }
}

final class TransactionServiceTests: AsyncSpec {
    override class func spec() {
        describe("TransactionService") {
            var transactionService: TransactionService!
            var mocks: MockFactory!
            var mockPurchaseDelegate: MockPurchaseDelegate!
            var mockAppStoreProduct: MockStoreProduct!
            var mockProduct: StoreProduct!
            var mockNativePurchaseAdapter: MockNativeStoreKitPurchaseAdapter!
            var mockTransactionObserver: MockTransactionObserver!
            var pendingStorageURL: URL!
            var dateProvider: MockDateProvider!
            var configuration: NuxieConfiguration!
            var settings: NuxieRuntimeSettings!
            var eventSink: RecordingTransactionEventSink!
            var introTokenProvider: RecordingIntroEligibilityTokenProvider!
            var introOverrideHealth: IntroEligibilityOverrideHealth!
            var mockTestStore: MockNuxieTestStore!
            var featureService: RecordingFeatureService!
            var identityService: MockIdentityService!
            var purchaseStorageScope: PurchaseStorageScope!

            /// A TransactionService over the durable pending-purchase store in
            /// `pendingStorageURL` — building a second one models a process
            /// relaunch over the same storage.
            func makeTransactionService(
                pendingPurchaseStore: (any PendingPurchaseStoreProtocol)? = nil,
                accountOwnershipStore: any PurchaseAccountOwnershipStoreProtocol =
                    InMemoryPurchaseAccountOwnershipStore()
            ) -> TransactionService {
                let activeSettings = settings!
                let activeEventSink = eventSink!
                return TransactionService(
                    productService: mocks.productService,
                    transactionObserver: mockTransactionObserver,
                    pendingPurchaseStore: pendingPurchaseStore
                        ?? PendingPurchaseStore(
                            customStoragePath: pendingStorageURL,
                            scope: purchaseStorageScope
                        ),
                    accountOwnershipStore: accountOwnershipStore,
                    dateProvider: dateProvider,
                    settings: activeSettings,
                    eventSink: activeEventSink,
                    purchaseStorageScope: purchaseStorageScope,
                    identityService: identityService,
                    introEligibilityTokenProvider: introTokenProvider,
                    introEligibilityOverrideHealth: introOverrideHealth,
                    nativePurchaseAdapter: mockNativePurchaseAdapter,
                    featureService: featureService,
                    testStore: mockTestStore
                )
            }

            /// A store file that cannot be read right now: its permissions
            /// deny reading, as data protection does before the first unlock.
            func writeUnreadableStore(fileName: String) throws -> (URL, Data) {
                let directory = purchaseStorageScope.storageDirectory(
                    customStoragePath: pendingStorageURL
                )
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                let file = directory.appendingPathComponent(fileName)
                let contents = Data("{}".utf8)
                try contents.write(to: file)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o000],
                    ofItemAtPath: file.path
                )
                return (file, contents)
            }

            /// The deferred binding a later delivery of the product would
            /// match, if any.
            func pendingBinding(_ service: TransactionService) async -> PendingPurchaseRecord? {
                guard case .unique(let record) = await service.pendingPurchaseOwnership(
                    productId: mockProduct.storeProductId
                ) else { return nil }
                return record
            }

            /// Resolves the deferred purchase the way the delivery that
            /// matched its binding does: by the binding's own identity. False
            /// when no deferred binding is left to match.
            func resolveDeferred(_ service: TransactionService) async -> Bool {
                guard let record = await pendingBinding(service) else { return false }
                return await service.retireCheckoutBinding(
                    named: record.checkoutCompletionEventId
                )
            }

            /// The SDK's store as a Nux Experience reaches it, over products
            /// `provider` holds and this test's transaction service.
            func nuxStore(_ provider: MockStoreKitProductProvider) -> NuxieStoreService {
                NuxieStoreService(
                    products: ProductService(productProvider: provider),
                    transactions: transactionService
                )
            }

            /// A version of a Nux Experience, as its profile lists it.
            func paywall(_ versionId: String = "ver_paywall_3") throws -> NuxPublication {
                try JSONDecoder().decode(NuxPublication.self, from: Data("""
                    {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_paywall",
                     "experienceVersionId": "\(versionId)", "versionNumber": 3, "environment": "test",
                     "appPlatformId": "app_ios", "buildId": "build_3",
                     "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
                     "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
                     "assets": []}
                    """.utf8))
            }

            func contentsAllowingReading(_ file: URL) throws -> Data {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o644],
                    ofItemAtPath: file.path
                )
                return try Data(contentsOf: file)
            }

            beforeEach {
                mocks = MockFactory.shared

                // Keep StoreKit's real transaction observer out of unit tests
                mockTransactionObserver = MockTransactionObserver()

                // Create mock purchase delegate
                mockPurchaseDelegate = MockPurchaseDelegate()
                mockNativePurchaseAdapter = MockNativeStoreKitPurchaseAdapter()
                mockTestStore = nil

                // Create a test configuration with the purchase delegate
                configuration = NuxieConfiguration(apiKey: "test-api-key")
                configuration.purchaseDelegate = mockPurchaseDelegate
                settings = NuxieRuntimeSettings(configuration: configuration)
                eventSink = RecordingTransactionEventSink()
                introTokenProvider = RecordingIntroEligibilityTokenProvider()
                introOverrideHealth = IntroEligibilityOverrideHealth()
                featureService = RecordingFeatureService()
                identityService = MockIdentityService()
                purchaseStorageScope = PurchaseStorageScope(
                    appIdentifierHash: "test-app-key",
                    environment: "production",
                    storeEnvironment: .appStore
                )

                pendingStorageURL = URL(
                    fileURLWithPath: NSTemporaryDirectory(), isDirectory: true
                ).appendingPathComponent("nuxie-txn-\(UUID().uuidString)", isDirectory: true)
                dateProvider = MockDateProvider()

                // Create transaction service with explicit collaborators
                transactionService = makeTransactionService()

                // Create mock product
                mockAppStoreProduct = MockStoreProduct(
                    id: "com.test.product",
                    displayName: "Test Product",
                    description: "Test Description",
                    price: 9.99,
                    displayPrice: "$9.99"
                )
                mockProduct = StoreProduct(
                    productId: "product",
                    storeProductId: mockAppStoreProduct.id,
                    placementId: "placement",
                    name: mockAppStoreProduct.displayName,
                    description: mockAppStoreProduct.description,
                    price: mockAppStoreProduct.displayPrice,
                    period: nil,
                    productType: mockAppStoreProduct.productType,
                    appStoreProduct: mockAppStoreProduct
                )
                mockProduct.purchaseContext = PurchaseCommercialContext(
                    offer: .journey(
                        release: AuthenticatedJourneyReleaseID(
                            identity: JourneyReleaseIdentity(
                                appId: "app-1",
                                environment: "live",
                                experienceId: "experience-1",
                                experienceVersionId: "version-1",
                                buildId: "build-1",
                                versionNumber: 1,
                                publishedAt: "2026-08-19T00:00:00Z",
                                publishedAtSeq: 1
                            ),
                            descriptorSHA256: String(repeating: "a", count: 64)
                        ),
                        placementId: "placement",
                        productId: "product"
                    ),
                    storeProductId: mockAppStoreProduct.id,
                    displayPrice: mockAppStoreProduct.displayPrice,
                    price: NSDecimalNumber(decimal: mockAppStoreProduct.price).doubleValue
                )
            }

            afterEach {
                // Clean up
                mockPurchaseDelegate.reset()
                if let pendingStorageURL {
                    try? FileManager.default.removeItem(at: pendingStorageURL)
                }
            }

            it("does not consume unreadable pending state as retired") {
                let (file, contents) = try writeUnreadableStore(
                    fileName: "pending-purchases.json"
                )
                transactionService = makeTransactionService()

                let ownership = await transactionService.pendingPurchaseOwnership(
                    productId: mockProduct.storeProductId
                )
                guard case .unavailable = ownership else {
                    fail("Expected unavailable pending ownership")
                    return
                }
                await expect {
                    await transactionService.retireCheckoutBinding(
                        named: "unreadable-checkout"
                    )
                }.to(beFalse())
                expect(try contentsAllowingReading(file)) == contents
            }

            it("does not consume unreadable account ownership as absent") {
                let (file, contents) = try writeUnreadableStore(
                    fileName: "account-ownership.json"
                )
                let store = PurchaseAccountOwnershipStore(
                    customStoragePath: pendingStorageURL,
                    scope: purchaseStorageScope
                )
                transactionService = makeTransactionService(
                    accountOwnershipStore: store
                )
                let token = purchaseStorageScope.appAccountToken(
                    distinctId: "test-user"
                )

                let authority = await transactionService.durablePurchaseEvidenceAuthority(
                    appAccountToken: token,
                    productId: mockProduct.storeProductId
                )
                guard case .unreadable = authority else {
                    fail("Expected unreadable purchase authority")
                    return
                }
                expect(try contentsAllowingReading(file)) == contents
            }
            
            describe("purchase") {
                it("persists exact protected recovery context before native StoreKit opens") {
                    settings.setPurchaseDelegate(nil)
                    mockProduct.localEntitlementGrants = [
                        StoreProduct.LocalEntitlementGrant(
                            featureId: "feature_credits",
                            featureExternalId: "credits",
                            purchaseUsageFeatureIds: ["api_calls", "feature_api_calls"],
                            allowanceType: "credits",
                            allowance: 10
                        )
                    ]
                    let suspended = SuspendedNativePurchaseAdapter()
                    transactionService = TransactionService(
                        productService: mocks.productService,
                        transactionObserver: mockTransactionObserver,
                        pendingPurchaseStore: PendingPurchaseStore(
                            customStoragePath: pendingStorageURL,
                            scope: purchaseStorageScope
                        ),
                        dateProvider: dateProvider,
                        settings: settings,
                        eventSink: eventSink,
                        purchaseStorageScope: purchaseStorageScope,
                        identityService: identityService,
                        nativePurchaseAdapter: suspended,
                        featureService: featureService
                    )

                    let correlation = CommerceOutcomeCorrelation(
                        eventId: "00000000-0000-7000-8000-000000000701",
                        distinctId: "test-user",
                        journeyId: "checkout-journey"
                    )
                    let purchase = Task {
                        try await transactionService.purchase(
                            mockProduct,
                            outcomeCorrelation: correlation
                        )
                    }
                    let receivedProduct = await suspended.receivedProduct(within: 30)
                    guard receivedProduct != nil else {
                        // Settle the purchase so a miss fails this test alone.
                        fail("the purchase never reached StoreKit")
                        purchase.cancel()
                        await suspended.complete(.cancelled)
                        return
                    }

                    let entries = PendingPurchaseStore(
                        customStoragePath: pendingStorageURL,
                        scope: purchaseStorageScope
                    ).load().valueTreatingAbsentAsEmpty([:])!
                    let record = entries.values.first
                    expect(record?.scope) == purchaseStorageScope
                    expect(record?.distinctId) == "test-user"
                    expect(record?.commercialContext.placementId) == "placement"
                    expect(record?.commercialContext.productId) == "product"
                    expect(record?.commercialContext.journeyId) == "checkout-journey"
                    expect(mockProduct.purchaseContext?.journeyId).to(beNil())
                    expect(record?.commercialContext.experienceId) ==
                        "experience-1"
                    expect(record?.productFeatureIds) == [
                        "api_calls", "credits", "feature_api_calls", "feature_credits",
                    ]
                    // The selector metadata is retained even though fixed
                    // balances are deliberately not projected locally.
                    expect(record?.localEntitlementGrants).to(beEmpty())
                    expect(record?.appAccountToken) == purchaseStorageScope.appAccountToken(
                        distinctId: "test-user"
                    )
                    expect(record?.checkoutCompletionEventId) == correlation.eventId
                    expect(receivedProduct?.nativeCheckoutAppAccountToken) == record?.appAccountToken

                    await suspended.complete(.cancelled)
                    await expect { try await purchase.value }.to(
                        throwError(StoreKitError.purchaseCancelled)
                    )
                    expect(PendingPurchaseStore(
                        customStoragePath: pendingStorageURL,
                        scope: purchaseStorageScope
                    ).load().valueTreatingAbsentAsEmpty([:])!).to(beEmpty())
                }

                it("uses the isolated Test Store without invoking StoreKit or the delegate") {
                    mockTestStore = MockNuxieTestStore()
                    transactionService = makeTransactionService()
                    let correlation = CommerceOutcomeCorrelation(
                        eventId: "00000000-0000-7000-8000-000000000702",
                        distinctId: "test-user"
                    )

                    await expect {
                        try await transactionService.purchase(
                            mockProduct,
                            outcomeCorrelation: correlation
                        )
                    }.toNot(throwError())

                    let purchaseCalls = await mockTestStore.purchaseCalls
                    expect(purchaseCalls) == 1
                    let purchaseDistinctIds = await mockTestStore.purchaseDistinctIds
                    expect(purchaseDistinctIds) == ["test-user"]
                    expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                    expect(mockPurchaseDelegate.purchaseCalled).to(beFalse())
                    let outcomes = await mockTransactionObserver.committedOutcomes
                    expect(outcomes).to(haveCount(1))
                    expect(outcomes.first?.kind) == .externalPurchased
                    expect(outcomes.first?.source) == "checkout"
                    expect(outcomes.first?.transactionId) == "test-transaction"
                    expect(outcomes.first?.distinctId) == "test-user"
                    expect(outcomes.first?.productId) == "product"
                    expect(outcomes.first?.placementId) == "placement"
                    expect(outcomes.first?.storeProductId) == "com.test.product"
                    expect(outcomes.first?.testStore) == true
                    expect(outcomes.first?.outcomeEventId) == correlation.eventId
                }

                it("unlocks the Features the server granted for a Test Store purchase") {
                    mockTestStore = MockNuxieTestStore()
                    await mockTestStore.setPurchaseResponse(
                        NuxieTestStorePurchaseResponse(
                            result: .purchased(nil),
                            transactionId: "test-transaction",
                            features: [PurchaseFeature(
                                id: "feature_pro", extId: "pro-training", type: .boolean,
                                allowed: true, balance: nil, unlimited: false
                            )]
                        )
                    )
                    transactionService = makeTransactionService()

                    await expect {
                        try await transactionService.purchase(mockProduct)
                    }.toNot(throwError())

                    let updates = await featureService.purchaseUpdates
                    expect(updates.map(\.featureIds)) == [["feature_pro"]]
                    expect(updates.map(\.distinctId)) == ["test-user"]
                    let outcomes = await mockTransactionObserver.committedOutcomes
                    expect(outcomes.first?.testStore) == true
                }

                it("marks a failed Test Store outcome with its checkout environment") {
                    mockTestStore = MockNuxieTestStore()
                    await mockTestStore.setPurchaseResponse(
                        NuxieTestStorePurchaseResponse(
                            result: .failed(StoreKitError.purchaseFailed(nil))
                        )
                    )
                    transactionService = makeTransactionService()
                    settings.setPurchaseDelegate(nil)
                    let correlation = CommerceOutcomeCorrelation(
                        eventId: "00000000-0000-7000-8000-000000000703",
                        distinctId: "test-user"
                    )

                    await expect {
                        try await transactionService.purchase(
                            mockProduct,
                            outcomeCorrelation: correlation
                        )
                    }.to(throwError { error in
                        guard let storeKitError = error as? Nuxie.StoreKitError,
                              case .purchaseFailed = storeKitError else {
                            return fail("Expected purchaseFailed, got \(error)")
                        }
                    })

                    let failed = eventSink.events.first(where: {
                        $0.name == SystemEventNames.purchaseFailed
                    })?.properties
                    expect(failed?["test_store"] as? Bool) == true
                    expect(eventSink.routedEventIds) == [correlation.eventId]
                }

                context("with purchase delegate configured") {
                    it("commits a purchased callback as an external declaration") {
                        mockPurchaseDelegate.configureForSuccess()
                        
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())
                        
                        expect(mockPurchaseDelegate.purchaseCalled).to(beTrue())
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.productId).to(equal(mockProduct.productId))
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.placementId) == "placement"
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.storeProductId) == "com.test.product"
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.productType) == .nonConsumable
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.appStoreProduct?.id) == "com.test.product"
                        expect(mockPurchaseDelegate.lastPurchasedProduct?
                            .nativeCheckoutAppAccountToken).to(beNil())
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                        expect(mockNativePurchaseAdapter.finishCallCount) == 0
                        let scanned = await mockTransactionObserver
                            .syncCurrentEntitlementsCalled
                        expect(scanned) == false
                        let evidence = await mockTransactionObserver.recordedPurchaseIds
                        expect(evidence).to(beEmpty())
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .externalPurchased
                        expect(outcomes.first?.source) == "external_delegate"
                        expect(outcomes.first?.operationId?.isEmpty) == false
                        expect(outcomes.first?.transactionId).to(beNil())
                        expect(outcomes.first?.distinctId) == "test-user"
                        expect(outcomes.first?.productId) == "product"
                        expect(outcomes.first?.placementId) == "placement"
                        expect(outcomes.first?.storeProductId) == "com.test.product"
                        expect(outcomes.first?.testStore) == false
                    }

                    it("passes the exact retained native product object to the delegate") {
                        let native = ReferenceMockStoreProduct(MockStoreProduct(
                            id: "com.test.reference-delegate",
                            displayName: "Reference",
                            price: 2.99,
                            displayPrice: "$2.99"
                        ))
                        var shown = try await StoreProductResolver().resolve(
                            experienceVersionId: "version-reference-delegate",
                            authorization: nil,
                            productId: "reference-delegate",
                            placementId: "paywall:reference-delegate",
                            productType: .nonConsumable,
                            appStoreProduct: native,
                            options: .default
                        )
                        shown.purchaseContext = PurchaseCommercialContext(
                            offer: .journey(
                                release: mockProduct.purchaseContext!.release!,
                                placementId: shown.placementId!,
                                productId: shown.productId
                            ),
                            storeProductId: shown.storeProductId
                        )
                        mockPurchaseDelegate.configureForSuccess()

                        _ = try await transactionService.purchase(shown)

                        guard let purchasedNative = mockPurchaseDelegate
                            .lastPurchasedProduct?.appStoreProduct
                            as? ReferenceMockStoreProduct else {
                            fail("Expected the delegate to retain the reference-backed product")
                            return
                        }
                        expect(purchasedNative === native) == true
                    }

                    it("does not grant Nuxie Feature Access for an unmapped provider purchase") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.configureForSuccess()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())

                        let purchaseUpdateCount = await featureService.purchaseUpdateCount
                        expect(purchaseUpdateCount) == 0
                    }

                    it("does not project signed product grants from a delegate outcome") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.configureForSuccess()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())

                        let purchaseUpdateCount = await featureService.purchaseUpdateCount
                        expect(purchaseUpdateCount) == 0
                    }

                    it("mints one operation id per purchased delegate callback") {
                        mockPurchaseDelegate.configureForSuccess()

                        _ = try await transactionService.purchase(mockProduct)
                        _ = try await transactionService.purchase(mockProduct)

                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes.map(\.kind)) == [
                            .externalPurchased, .externalPurchased,
                        ]
                        let operationIds = outcomes.compactMap(\.operationId)
                        expect(operationIds).to(haveCount(2))
                        expect(Set(operationIds)).to(haveCount(2))
                    }

                    it("passes Journey product grants through the external delegate") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.purchaseResult = .purchased

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())

                        expect(
                            mockPurchaseDelegate.lastPurchasedProduct?
                                .localEntitlementGrants.map(\.featureId)
                        ).to(equal(["feature_premium"]))
                    }

                    it("does not attribute a suspended checkout to a new customer") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.simulatedDelay = 0.2
                        mockPurchaseDelegate.configureForSuccess()

                        let purchase = Task {
                            try await transactionService.purchase(mockProduct)
                        }
                        await expect(mockPurchaseDelegate.purchaseCalled).toEventually(
                            beTrue(),
                            timeout: .seconds(1)
                        )
                        identityService.setDistinctId("customer-b")

                        _ = try await purchase.value

                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .externalPurchased
                        expect(outcomes.first?.distinctId) == "test-user"
                    }

                    it("keeps provider fixed quotas and credits server-authoritative") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_exports",
                                featureExternalId: "exports",
                                allowanceType: "fixed",
                                allowance: 10
                            ),
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_credits",
                                featureExternalId: "credits",
                                allowanceType: "credits",
                                allowance: 10
                            )
                        ]
                        mockPurchaseDelegate.configureForSuccess()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())

                        let purchaseUpdateCount = await featureService.purchaseUpdateCount
                        expect(purchaseUpdateCount) == 0
                    }

                    it("mints a fresh eligibility token before invoking the delegate") {
                        let token = "e30.e30.Y2hlY2tvdXQ"
                        await introTokenProvider.setToken(token)
                        mockPurchaseDelegate.configureForSuccess()
                        var overrideProduct = StoreProduct(
                            productId: mockProduct.productId,
                            storeProductId: mockProduct.storeProductId,
                            placementId: mockProduct.placementId,
                            name: mockProduct.name,
                            price: mockProduct.price,
                            period: mockProduct.period,
                            productType: mockProduct.productType,
                            billingPlan: .monthly,
                            introEligibilityTokenRequest: .init(
                                experienceVersionId: "version_123",
                                placementId: mockProduct.placementId!,
                                authorization: .init(
                                    distinctId: "test-user",
                                    journeyId: "journey-1",
                                    legId: String(repeating: "a", count: 64),
                                    descriptorSha256: String(repeating: "b", count: 64)
                                )
                            ),
                            appStoreProduct: mockAppStoreProduct
                        )
                        overrideProduct.purchaseContext = PurchaseCommercialContext(
                            offer: .journey(
                                release: mockProduct.purchaseContext!.release!,
                                placementId: overrideProduct.placementId!,
                                productId: overrideProduct.productId
                            ),
                            storeProductId: overrideProduct.storeProductId
                        )

                        await expect {
                            try await transactionService.purchase(overrideProduct)
                        }.toNot(throwError())

                        guard let purchased = mockPurchaseDelegate.lastPurchasedProduct else {
                            fail("Expected the delegate to receive the checkout product")
                            return
                        }
                        var expected = Set<Product.PurchaseOption>()
                        #if compiler(>=6.1)
                        expected.insert(
                            .introductoryOfferEligibility(compactJWS: token)
                        )
                        #endif
                        #if compiler(>=6.3.2)
                        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, watchOS 26.4, *) {
                            expected.insert(.billingPlanType(.monthly))
                        }
                        #endif
                        expect(purchased.storeKitPurchaseOptions) == expected
                        let requests = await introTokenProvider.requests()
                        expect(requests) == [
                            .init(
                                experienceVersionId: "version_123",
                                placementId: mockProduct.placementId!,
                                authorization: .init(
                                    distinctId: "test-user",
                                    journeyId: "journey-1",
                                    legId: String(repeating: "a", count: 64),
                                    descriptorSha256: String(repeating: "b", count: 64)
                                )
                            ),
                        ]
                    }

                    it("rejects eligibility authority prepared for a previous customer") {
                        await introTokenProvider.setToken("e30.e30.c3RhbGU")
                        mockPurchaseDelegate.configureForSuccess()
                        let staleProduct = StoreProduct(
                            productId: mockProduct.productId,
                            storeProductId: mockProduct.storeProductId,
                            placementId: mockProduct.placementId,
                            name: mockProduct.name,
                            price: mockProduct.price,
                            period: mockProduct.period,
                            productType: mockProduct.productType,
                            introEligibilityTokenRequest: .init(
                                experienceVersionId: "version_123",
                                placementId: mockProduct.placementId!,
                                authorization: .init(
                                    distinctId: "previous-customer",
                                    journeyId: "journey-1",
                                    legId: String(repeating: "a", count: 64),
                                    descriptorSha256: String(repeating: "b", count: 64)
                                )
                            ),
                            appStoreProduct: mockAppStoreProduct
                        )

                        await expect {
                            try await transactionService.purchase(staleProduct)
                        }.to(throwError(StoreKitError.productTermsChanged(
                            staleProduct.storeProductId
                        )))

                        expect(mockPurchaseDelegate.purchaseCalled).to(beFalse())
                        let requests = await introTokenProvider.requests()
                        expect(requests).to(beEmpty())
                    }
                    
                    it("should throw purchaseCancelled when user cancels") {
                        mockPurchaseDelegate.configureForCancellation()
                        
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchaseCancelled))
                        
                        expect(mockPurchaseDelegate.purchaseCalled).to(beTrue())
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .cancelled
                        expect(outcomes.first?.source) == "external_delegate"
                    }
                    
                    it("should throw purchaseFailed when purchase fails") {
                        let error = StoreKitError.networkUnavailable
                        mockPurchaseDelegate.configureForFailure(error: error)
                        
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError())
                        
                        expect(mockPurchaseDelegate.purchaseCalled).to(beTrue())
                        expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.purchaseFailed
                        }.count) == 1
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .failed
                        expect(outcomes.first?.source) == "external_delegate"
                        expect(outcomes.first?.failureReason) == error.localizedDescription
                    }

                    it("reloads when a custom delegate reports product unavailable") {
                        mockPurchaseDelegate.configureForFailure(
                            error: Product.PurchaseError.productUnavailable
                        )

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.productTermsChanged(
                            mockProduct.storeProductId
                        )))

                        expect(eventSink.events.map(\.name)).toNot(
                            contain(SystemEventNames.purchaseFailed)
                        )
                    }
                    
                    it("should throw purchasePending when purchase is pending") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.configureForPending()
                        
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))
                        
                        expect(mockPurchaseDelegate.purchaseCalled).to(beTrue())
                        expect(mockPurchaseDelegate.lastPurchasedProduct?
                            .nativeCheckoutAppAccountToken).to(beNil())
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .pending
                        expect(outcomes.first?.source) == "external_delegate"
                        let pendingRecord = await pendingBinding(transactionService)
                        expect(pendingRecord).to(beNil())
                    }

                    it("does not persist pending grants for an external delegate") {
                        mockProduct.localEntitlementGrants = [
                            StoreProduct.LocalEntitlementGrant(
                                featureId: "feature_premium",
                                featureExternalId: "premium",
                                allowanceType: nil,
                                allowance: nil
                            )
                        ]
                        mockPurchaseDelegate.configureForPending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        let pendingRecord = await pendingBinding(transactionService)
                        expect(pendingRecord?.localEntitlementGrants).to(beNil())
                    }

                    it("should not emit purchase_failed from native purchase when purchase is pending") {
                        mockPurchaseDelegate.simulatedDelay = 0
                        mockPurchaseDelegate.configureForPending()
                        mocks.productService.mockProducts = [mockAppStoreProduct]
                        let pendingAppStoreProduct = mockAppStoreProduct!
                        var pendingProduct = StoreProduct(
                            productId: "product",
                            storeProductId: pendingAppStoreProduct.id,
                            placementId: "placement",
                            name: pendingAppStoreProduct.displayName,
                            price: pendingAppStoreProduct.displayPrice,
                            period: nil,
                            appStoreProduct: pendingAppStoreProduct
                        )
                        pendingProduct.purchaseContext = mockProduct.purchaseContext
                        let retainedPendingProduct = pendingProduct
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "flow-purchase-pending",
                                products: [retainedPendingProduct],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(placementId: "placement")
                        }

                        await expect(mockPurchaseDelegate.purchaseCalled).toEventually(beTrue(), timeout: .seconds(2))
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        let emittedNames = await MainActor.run {
                            controller.emittedSystemEvents.map(\.name)
                        }
                        expect(emittedNames).toNot(contain(SystemEventNames.purchaseFailed))
                        expect(emittedNames.filter {
                            $0 == SystemEventNames.purchasePending
                        }.count) == 1
                    }

                    it("routes cancellation to the Journey exactly once") {
                        mockPurchaseDelegate.simulatedDelay = 0
                        mockPurchaseDelegate.configureForCancellation()
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let retainedProduct = mockProduct!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "purchase-cancelled",
                                products: [retainedProduct],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(placementId: retainedProduct.placementId!)
                        }

                        await expect(mockPurchaseDelegate.purchaseCalled).toEventually(
                            beTrue(),
                            timeout: .seconds(2)
                        )
                        await expect {
                            await MainActor.run {
                                controller.emittedSystemEvents.filter {
                                    $0.name == SystemEventNames.purchaseCancelled
                                }.count
                            }
                        }.toEventually(equal(1), timeout: .seconds(2))
                    }

                    it("routes a correlated cancellation under the claimed effect id") {
                        mockPurchaseDelegate.simulatedDelay = 0
                        mockPurchaseDelegate.configureForCancellation()
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let retainedProduct = mockProduct!
                        let correlation = CommerceOutcomeCorrelation(
                            eventId: "00000000-0000-7000-8000-000000000705",
                            distinctId: "test-user"
                        )
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "correlated-purchase-cancelled",
                                products: [retainedProduct],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(
                                placementId: retainedProduct.placementId!,
                                outcomeCorrelation: correlation
                            )
                        }

                        await expect(eventSink.routedEventIds).toEventually(
                            equal([correlation.eventId]),
                            timeout: .seconds(2)
                        )
                        expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.purchaseCancelled
                        }.count) == 1
                        let legacyEmissions = await MainActor.run {
                            controller.emittedSystemEvents.filter {
                                $0.name == SystemEventNames.purchaseCancelled
                            }
                        }
                        expect(legacyEmissions).to(beEmpty())
                    }

                    it("purchases a product resolved after navigating to a later screen") {
                        mockPurchaseDelegate.simulatedDelay = 0
                        mockPurchaseDelegate.configureForSuccess()
                        let destinationProduct = mockAppStoreProduct!
                        mocks.productService.mockProducts = [destinationProduct]
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "flow-later-screen-product",
                                products: [],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }
                        var resolved = StoreProduct(
                            productId: "destination-product",
                            storeProductId: destinationProduct.id,
                            placementId: "destination:placement",
                            name: destinationProduct.displayName,
                            price: destinationProduct.displayPrice,
                            period: nil,
                            appStoreProduct: destinationProduct
                        )
                        resolved.purchaseContext = PurchaseCommercialContext(
                            offer: .journey(
                                release: mockProduct.purchaseContext!.release!,
                                placementId: resolved.placementId!,
                                productId: resolved.productId
                            ),
                            storeProductId: resolved.storeProductId
                        )
                        let retainedResolvedProduct = resolved

                        await MainActor.run {
                            controller.mergeResolvedProducts([retainedResolvedProduct])
                            controller.performPurchase(
                                placementId: "destination:placement"
                            )
                        }

                        await expect(mockPurchaseDelegate.purchaseCalled).toEventually(
                            beTrue(),
                            timeout: .seconds(2)
                        )
                        let purchasedPlacement = await MainActor.run {
                            controller.products.first?.placementId
                        }
                        expect(purchasedPlacement) == "destination:placement"
                    }
                }
                
                context("without purchase delegate configured") {
                    it("uses native StoreKit with the exact retained StoreProduct") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureVerifiedPurchase(
                            productId: mockProduct.storeProductId
                        )

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.toNot(throwError())

                        expect(mockNativePurchaseAdapter.purchasedProducts.count) == 1
                        expect(mockNativePurchaseAdapter.purchasedProducts.first) == mockProduct
                        expect(mocks.productService.fetchProductsCalled) == false
                    }

                    it("syncs and finishes verified native evidence") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureVerifiedPurchase(
                            productId: mockProduct.storeProductId
                        )

                        let result = try await transactionService.purchase(mockProduct)
                        expect(result.syncTask).toNot(beNil())
                        let synced = await result.syncTask?.value

                        expect(synced) == true
                        let recorded = await mockTransactionObserver.recordedPurchaseIds
                        expect(recorded).to(haveCount(1))
                        let recordedCustomers = await mockTransactionObserver
                            .recordedPurchaseDistinctIds
                        expect(recordedCustomers) == ["test-user"]
                        let calls = await mockTransactionObserver.syncCalls
                        expect(calls.count) == 1
                        expect(calls.first?.productId) == mockProduct.storeProductId
                        expect(mockNativePurchaseAdapter.finishCallCount) == 1
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .verified
                        expect(outcomes.first?.source) == "checkout"
                    }

                    it("records but does not finish host-owned evidence in observer mode") {
                        settings.setPurchaseDelegate(nil)
                        settings.setPurchaseHandlingMode(.observer)
                        mockNativePurchaseAdapter.configureVerifiedPurchase(
                            productId: mockProduct.storeProductId
                        )

                        let result = try await transactionService.purchase(mockProduct)
                        _ = await result.syncTask?.value

                        let finishRequirements = await mockTransactionObserver
                            .recordedPurchaseFinishRequirements
                        expect(finishRequirements) == [false]
                        expect(mockNativePurchaseAdapter.finishCallCount) == 0
                    }

                    it("finishes verified native evidence before a failed sync") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureVerifiedPurchase(
                            productId: mockProduct.storeProductId
                        )
                        await mockTransactionObserver.setNextSyncResult(false)

                        let result = try await transactionService.purchase(mockProduct)
                        let synced = await result.syncTask?.value

                        expect(synced) == false
                        expect(mockNativePurchaseAdapter.finishCallCount) == 1
                    }

                    it("invalidates stale StoreKit details after native checkout fails") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureFailed(StoreKitError.networkUnavailable)

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError())

                        expect(mocks.productService.invalidatedProductIds) == [
                            mockProduct.storeProductId
                        ]
                    }

                    it("reloads after StoreKit rejects the retained product as unavailable") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureProductTermsChanged()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.productTermsChanged(
                            mockProduct.storeProductId
                        )))

                        expect(mocks.productService.invalidatedProductIds) == [
                            mockProduct.storeProductId
                        ]
                    }

                    it("does not refetch StoreKit and purchases the retained presented product") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureVerifiedPurchase(
                            productId: "com.test.subscription"
                        )
                        let shownNative = ReferenceMockStoreProduct(MockStoreProduct(
                            id: "com.test.subscription",
                            displayName: "Pro",
                            price: 9.99,
                            displayPrice: "$9.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: .init(value: 1, unit: .month)
                        ))
                        var shown = try await StoreProductResolver().resolve(
                            experienceVersionId: "version-terms",
                            authorization: nil,
                            productId: "pro",
                            placementId: "paywall:pro",
                            productType: .autoRenewable,
                            appStoreProduct: shownNative,
                            options: .default
                        )
                        shown.purchaseContext = PurchaseCommercialContext(
                            offer: .journey(
                                release: mockProduct.purchaseContext!.release!,
                                placementId: shown.placementId!,
                                productId: shown.productId
                            ),
                            storeProductId: shown.storeProductId
                        )
                        mocks.productService.mockProducts = [MockStoreProduct(
                            id: shownNative.id,
                            displayName: "Pro",
                            price: 12.99,
                            displayPrice: "$12.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: .init(value: 1, unit: .month)
                        )]

                        await expect {
                            try await transactionService.purchase(shown)
                        }.toNot(throwError())

                        expect(mocks.productService.fetchProductsCalled) == false
                        expect(mocks.productService.invalidatedProductIds).to(beEmpty())
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(haveCount(1))
                        guard let purchasedNative = mockNativePurchaseAdapter
                            .purchasedProducts.first?.appStoreProduct
                            as? ReferenceMockStoreProduct else {
                            fail("Expected native checkout to retain the reference-backed product")
                            return
                        }
                        expect(purchasedNative === shownNative) == true
                    }

                    it("runs the iOS-owned App Store intro eligibility fixture for display and purchase") {
                        let url = URL(fileURLWithPath: #filePath)
                            .deletingLastPathComponent().deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent()
                            .appendingPathComponent("fixtures/purchases/app-store-intro-eligibility.json")
                        let fixture = try JSONDecoder().decode(
                            AppStoreIntroEligibilityFixture.self,
                            from: Data(contentsOf: url)
                        )
                        expect(fixture.suite) == "purchases/app-store-intro-eligibility"
                        expect(fixture.version) == 1
                        expect(fixture.owner) == "ios"
                        expect(fixture.platform) == "apple_app_store"
                        expect(fixture.cases).toNot(beEmpty())
                        settings.setPurchaseDelegate(nil)
                        let statesByName: [String: Product.SubscriptionInfo.RenewalState] = [
                            "subscribed": .subscribed, "inGracePeriod": .inGracePeriod,
                            "inBillingRetryPeriod": .inBillingRetryPeriod,
                            "expired": .expired, "revoked": .revoked,
                        ]
                        for vector in fixture.cases {
                            expect(vector.actions).toNot(beEmpty())
                            for (index, action) in vector.actions.enumerated() {
                                let states = action.subscriptionGroupStates.compactMap { statesByName[$0] }
                                expect(states.count) == action.subscriptionGroupStates.count
                                let native = ReferenceMockStoreProduct(MockStoreProduct(
                                    id: "com.test.fixture-intro.\(index)",
                                    displayName: "Trial",
                                    price: 9.99,
                                    displayPrice: "$9.99",
                                    productType: .autoRenewable,
                                    subscriptionPeriod: .init(value: 1, unit: .month),
                                    introductoryTerms: .init(
                                        price: "$0.00", period: .week, periodCount: 1,
                                        cycles: 1, paymentMode: .freeTrial, trialPeriodText: "1 week"
                                    ),
                                    eligibleForIntroOffer: vector.eligibleForIntroOffer,
                                    subscriptionGroupRenewalStates: states
                                ))
                                let authorization = IntroEligibilityAuthorizationContext(
                                    distinctId: "test-user", journeyId: "journey-1",
                                    legId: String(repeating: "a", count: 64),
                                    descriptorSha256: String(repeating: "b", count: 64)
                                )
                                var shown = try await StoreProductResolver(
                                    tokenProvider: introTokenProvider,
                                    overrideHealth: introOverrideHealth
                                ).resolve(
                                    experienceVersionId: "version-fixture-intro",
                                    authorization: vector.authorizationAvailable ? authorization : nil,
                                    productId: "trial",
                                    placementId: "paywall:trial",
                                    productType: .autoRenewable,
                                    appStoreProduct: native,
                                    options: .init(introEligibility: vector.introEligibility, billingPlan: .default)
                                )
                                shown.purchaseContext = PurchaseCommercialContext(
                                    offer: .journey(
                                        release: mockProduct.purchaseContext!.release!,
                                        placementId: shown.placementId!,
                                        productId: shown.productId
                                    ),
                                    storeProductId: shown.storeProductId
                                )
                                mockNativePurchaseAdapter.configureVerifiedPurchase(
                                    transactionId: "fixture-intro-\(index)",
                                    originalTransactionId: "fixture-intro-\(index)",
                                    productId: native.id
                                )
                                expect(shown.hasIntroductoryOffer) == action.expect.hasIntroductoryOffer
                                expect(shown.hasFreeTrial) == action.expect.hasFreeTrial
                                expect(shown.trialLabel) == action.expect.trialLabel
                                expect(shown.introEligibilityTokenRequest != nil) == action.expect.purchaseEligibilityOverride
                                _ = try await transactionService.purchase(shown)
                                guard let purchased = mockNativePurchaseAdapter.purchasedProducts.last else {
                                    fail("Expected native checkout for \(vector.name)")
                                    return
                                }
                                expect(purchased.introductoryTerms == shown.introductoryTerms) == true
                                expect(purchased.introductoryOfferEligibilityJWS != nil) == action.expect.purchaseEligibilityOverride
                                var expected = Set<Product.PurchaseOption>()
                                if let accountToken = purchased.nativeCheckoutAppAccountToken {
                                    expected.insert(.appAccountToken(accountToken))
                                }
                                expect(purchased.storeKitPurchaseOptions) == expected
                                let requests = await introTokenProvider.requests()
                                expect(requests.count) == action.expect.tokenRequests
                                expect(native.eligibilityCheckCount) == 1
                                expect(native.groupStatusCheckCount) == 1
                            }
                        }
                    }

                    for mode in [AppStorePlacementOptions.IntroEligibility.alwaysEligible, .alwaysIneligible] {
                        for unavailable in ["no authorization", "failing token", "empty token", "malformed token", "suppressed health"] {
                            for automaticEligible in [true, false] {
                                for nativeCheckout in [true, false] {
                                    it("purchases \(mode) with \(unavailable), automatic=\(automaticEligible), native=\(nativeCheckout) without an override") {
                                        if nativeCheckout { settings.setPurchaseDelegate(nil) }
                                        mockPurchaseDelegate.configureForSuccess()
                                        mockPurchaseDelegate.simulatedDelay = 0
                                        await introTokenProvider.setToken(
                                            unavailable == "empty token" ? nil
                                                : unavailable == "malformed token" ? "invalid" : "e30.e30.c2ln"
                                        )
                                        await introTokenProvider.setFailure(unavailable == "failing token")
                                        let authorization = IntroEligibilityAuthorizationContext(
                                            distinctId: "test-user",
                                            journeyId: "journey-1",
                                            legId: String(repeating: "a", count: 64),
                                            descriptorSha256: String(repeating: "b", count: 64)
                                        )
                                        let request = IntroEligibilityTokenRequest(
                                            experienceVersionId: "version-fallback",
                                            placementId: "paywall:trial",
                                            authorization: authorization
                                        )
                                        if unavailable == "suppressed health" {
                                            await introOverrideHealth.suppress(request)
                                        }
                                        let native = ReferenceMockStoreProduct(MockStoreProduct(
                                            id: "com.test.fallback",
                                            displayName: "Trial",
                                            price: 9.99,
                                            displayPrice: "$9.99",
                                            productType: .autoRenewable,
                                            subscriptionPeriod: .init(value: 1, unit: .month),
                                            introductoryTerms: .init(
                                                price: "$0.00", period: .week, periodCount: 1,
                                                cycles: 1, paymentMode: .freeTrial, trialPeriodText: "1 week"
                                            ),
                                            eligibleForIntroOffer: automaticEligible
                                        ))
                                        var shown = try await StoreProductResolver(
                                            tokenProvider: introTokenProvider,
                                            overrideHealth: introOverrideHealth
                                        ).resolve(
                                            experienceVersionId: request.experienceVersionId,
                                            authorization: unavailable == "no authorization" ? nil : authorization,
                                            productId: "trial",
                                            placementId: request.placementId,
                                            productType: .autoRenewable,
                                            appStoreProduct: native,
                                            options: .init(introEligibility: mode, billingPlan: .default)
                                        )
                                        shown.purchaseContext = PurchaseCommercialContext(
                                            offer: .journey(
                                                release: mockProduct.purchaseContext!.release!,
                                                placementId: shown.placementId!,
                                                productId: shown.productId
                                            ),
                                            storeProductId: shown.storeProductId
                                        )
                                        mockNativePurchaseAdapter.configureVerifiedPurchase(productId: native.id)
                                        expect(shown.hasFreeTrial) == automaticEligible
                                        expect(shown.trialLabel) == (automaticEligible ? "1 week" : "")
                                        expect(shown.introEligibilityTokenRequest).to(beNil())
                                        let beforeCheckout = await introTokenProvider.requests()
                                        // Signing recovering before checkout must not change the shown terms.
                                        await introTokenProvider.setFailure(false)
                                        await introTokenProvider.setToken("e30.e30.cmVjb3ZlcmVk")

                                        _ = try await transactionService.purchase(shown)

                                        let purchased = nativeCheckout
                                            ? mockNativePurchaseAdapter.purchasedProducts.first
                                            : mockPurchaseDelegate.lastPurchasedProduct
                                        expect(purchased).toNot(beNil())
                                        expect(purchased?.introductoryTerms == shown.introductoryTerms) == true
                                        expect(purchased?.introEligibilityTokenRequest).to(beNil())
                                        expect(purchased?.introductoryOfferEligibilityJWS).to(beNil())
                                        // Native checkout may add account correlation, but no eligibility option.
                                        var expected = Set<Product.PurchaseOption>()
                                        if let accountToken = purchased?.nativeCheckoutAppAccountToken {
                                            expected.insert(.appAccountToken(accountToken))
                                        }
                                        expect(purchased?.storeKitPurchaseOptions) == expected
                                        let afterCheckout = await introTokenProvider.requests()
                                        expect(afterCheckout) == beforeCheckout
                                        expect(mocks.productService.fetchProductsCalled) == false
                                        expect(native.eligibilityCheckCount) == 1
                                        expect(native.groupStatusCheckCount) == (automaticEligible ? 1 : 0)
                                    }
                                }
                            }
                        }
                    }

                    for mode in [AppStorePlacementOptions.IntroEligibility.alwaysEligible, .alwaysIneligible] {
                        it("applies working \(mode) with one fresh checkout token without re-resolving") {
                            let token = "e30.e30.Y2hlY2tvdXQ"
                            await introTokenProvider.setToken(token)
                            mockPurchaseDelegate.configureForSuccess()
                            mockPurchaseDelegate.simulatedDelay = 0
                            let native = ReferenceMockStoreProduct(MockStoreProduct(
                                id: "com.test.single-token",
                                displayName: "Trial",
                                price: 9.99,
                                displayPrice: "$9.99",
                                productType: .autoRenewable,
                                subscriptionPeriod: .init(value: 1, unit: .month),
                                introductoryTerms: .init(
                                    price: "$0.00",
                                    period: .week,
                                    periodCount: 1,
                                    cycles: 1,
                                    paymentMode: .freeTrial,
                                    trialPeriodText: "1 week"
                                ),
                                eligibleForIntroOffer: mode == .alwaysIneligible,
                                subscriptionGroupRenewalStates: mode == .alwaysEligible ? [.subscribed] : []
                            ))
                            let resolver = StoreProductResolver(
                                tokenProvider: introTokenProvider,
                                overrideHealth: introOverrideHealth
                            )
                            var shown = try await resolver.resolve(
                                experienceVersionId: "version-single-token",
                                authorization: .init(
                                    distinctId: "test-user",
                                    journeyId: "journey-1",
                                    legId: String(repeating: "a", count: 64),
                                    descriptorSha256: String(repeating: "b", count: 64)
                                ),
                                productId: "trial",
                                placementId: "paywall:trial",
                                productType: .autoRenewable,
                                appStoreProduct: native,
                                options: .init(
                                    introEligibility: mode,
                                    billingPlan: .default
                                )
                            )
                            expect(shown.hasFreeTrial) == (mode == .alwaysEligible)
                            shown.purchaseContext = PurchaseCommercialContext(
                                offer: .journey(
                                    release: mockProduct.purchaseContext!.release!,
                                    placementId: shown.placementId!,
                                    productId: shown.productId
                                ),
                                storeProductId: shown.storeProductId
                            )
                            mocks.productService.mockProducts = [native]

                            await expect {
                                try await transactionService.purchase(shown)
                            }.toNot(throwError())

                            // One probe resolved the shown eligibility. Checkout
                            // mints exactly one more JWS and installs it on the
                            // retained product passed to the delegate.
                            let tokenRequests = await introTokenProvider.requests()
                            expect(tokenRequests.count) == 2
                            expect(mocks.productService.fetchProductsCalled) == false
                            expect(
                                mockPurchaseDelegate.lastPurchasedProduct?
                                    .introductoryOfferEligibilityJWS
                            ) == token
                            expect(mockPurchaseDelegate.lastPurchasedProduct?.introductoryTerms == shown.introductoryTerms) == true
                            expect(native.eligibilityCheckCount) == 0
                            expect(native.groupStatusCheckCount) == 0
                        }
                    }

                    it(
                        "fails closed and closes a direct presentation when checkout authorization expires"
                    ) {
                        await introTokenProvider.setToken("e30.e30.cHJlc2VudGF0aW9u")
                        let shownNative = MockStoreProduct(
                            id: "com.test.direct-terms",
                            displayName: "Pro",
                            price: 9.99,
                            displayPrice: "$9.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: .init(value: 1, unit: .month),
                            introductoryTerms: .init(
                                price: "$0.00",
                                period: .week,
                                periodCount: 1,
                                cycles: 1,
                                paymentMode: .freeTrial,
                                trialPeriodText: "1 week"
                            )
                        )
                        let shown = try await StoreProductResolver(
                            tokenProvider: introTokenProvider,
                            overrideHealth: introOverrideHealth
                        ).resolve(
                            experienceVersionId: "version-direct-terms",
                            authorization: .init(
                                distinctId: "test-user",
                                journeyId: "journey-direct",
                                legId: String(repeating: "a", count: 64),
                                descriptorSha256: String(repeating: "b", count: 64)
                            ),
                            productId: "pro",
                            placementId: "paywall:pro",
                            productType: .autoRenewable,
                            appStoreProduct: shownNative,
                            options: .init(
                                introEligibility: .alwaysEligible,
                                billingPlan: .default
                            )
                        )
                        await introTokenProvider.setToken(nil)
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "version-direct-terms",
                                products: [shown],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(placementId: shown.placementId!)
                        }

                        await expect {
                            await MainActor.run {
                                controller.emittedSystemEvents.first(where: {
                                    $0.name == SystemEventNames.purchaseFailed
                                })?.properties["reason"] as? String
                            }
                        }.toEventually(
                            equal("product_terms_changed"),
                            timeout: .seconds(2)
                        )
                        await expect {
                            await MainActor.run {
                                controller.requestedDismissalReasons.count
                            }
                        }.toEventually(equal(1), timeout: .seconds(2))
                        let requestedError = await MainActor.run {
                            guard case .error(let error)? =
                                    controller.requestedDismissalReasons.first else {
                                return nil as Nuxie.StoreKitError?
                            }
                            return error as? Nuxie.StoreKitError
                        }
                        expect(requestedError) == .productTermsChanged(shown.storeProductId)
                    }

                    it("routes native product unavailability through one direct failure") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureProductTermsChanged()
                        let presentedProduct = mockProduct!
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "version-unavailable",
                                products: [presentedProduct],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(
                                placementId: presentedProduct.placementId!
                            )
                        }

                        await expect {
                            await MainActor.run {
                                controller.requestedDismissalReasons.count
                            }
                        }.toEventually(equal(1), timeout: .seconds(2))
                        let failures = await MainActor.run {
                            controller.emittedSystemEvents.filter {
                                $0.name == SystemEventNames.purchaseFailed
                            }
                        }
                        expect(failures.count) == 1
                        expect(failures.first?.properties["reason"] as? String) ==
                            "product_terms_changed"
                    }

                    it("keeps an override retryable after an unrelated purchase failure") {
                        settings.setPurchaseDelegate(nil)
                        await introTokenProvider.setToken("e30.e30.dG9rZW4")
                        let native = MockStoreProduct(
                            id: "com.test.trial",
                            displayName: "Trial",
                            price: 9.99,
                            displayPrice: "$9.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: .init(value: 1, unit: .month),
                            introductoryTerms: .init(
                                price: "$0.00",
                                period: .week,
                                periodCount: 1,
                                cycles: 1,
                                paymentMode: .freeTrial,
                                trialPeriodText: "1 week"
                            )
                        )
                        let options = AppStorePlacementOptions(
                            introEligibility: .alwaysEligible,
                            billingPlan: .default
                        )
                        let resolver = StoreProductResolver(
                            tokenProvider: introTokenProvider,
                            overrideHealth: introOverrideHealth
                        )
                        var shown = try await resolver.resolve(
                            experienceVersionId: "version-trial",
                            authorization: .init(
                                distinctId: "test-user",
                                journeyId: "journey-1",
                                legId: String(repeating: "a", count: 64),
                                descriptorSha256: String(repeating: "b", count: 64)
                            ),
                            productId: "trial",
                            placementId: "paywall:trial",
                            productType: .autoRenewable,
                            appStoreProduct: native,
                            options: options
                        )
                        shown.purchaseContext = mockProduct.purchaseContext
                        mocks.productService.mockProducts = [native]
                        mockNativePurchaseAdapter.configureFailed(
                            StoreKitError.networkUnavailable
                        )

                        await expect {
                            try await transactionService.purchase(shown)
                        }.to(throwError())
                        let retry = try await resolver.resolve(
                            experienceVersionId: "version-trial",
                            authorization: .init(
                                distinctId: "test-user",
                                journeyId: "journey-1",
                                legId: String(repeating: "a", count: 64),
                                descriptorSha256: String(repeating: "b", count: 64)
                            ),
                            productId: "trial",
                            placementId: "paywall:trial",
                            productType: .autoRenewable,
                            appStoreProduct: native,
                            options: options
                        )

                        expect(retry.hasFreeTrial) == true
                        expect(retry.introEligibilityTokenRequest).toNot(beNil())
                    }

                    it("suppresses only a classified invalid eligibility override") {
                        settings.setPurchaseDelegate(nil)
                        await introTokenProvider.setToken("e30.e30.dG9rZW4")
                        let native = MockStoreProduct(
                            id: "com.test.invalid-trial",
                            displayName: "Trial",
                            price: 9.99,
                            displayPrice: "$9.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: .init(value: 1, unit: .month),
                            introductoryTerms: .init(
                                price: "$0.00",
                                period: .week,
                                periodCount: 1,
                                cycles: 1,
                                paymentMode: .freeTrial,
                                trialPeriodText: "1 week"
                            ),
                            eligibleForIntroOffer: false
                        )
                        let options = AppStorePlacementOptions(
                            introEligibility: .alwaysEligible,
                            billingPlan: .default
                        )
                        let authorization = IntroEligibilityAuthorizationContext(
                            distinctId: "test-user",
                            journeyId: "journey-1",
                            legId: String(repeating: "a", count: 64),
                            descriptorSha256: String(repeating: "b", count: 64)
                        )
                        let resolver = StoreProductResolver(
                            tokenProvider: introTokenProvider,
                            overrideHealth: introOverrideHealth
                        )
                        var shown = try await resolver.resolve(
                            experienceVersionId: "version-invalid-trial",
                            authorization: authorization,
                            productId: "trial",
                            placementId: "paywall:invalid-trial",
                            productType: .autoRenewable,
                            appStoreProduct: native,
                            options: options
                        )
                        shown.purchaseContext = mockProduct.purchaseContext
                        mocks.productService.mockProducts = [native]
                        mockNativePurchaseAdapter.configureInvalidEligibilityOverride(
                            StoreKitError.apiMisuse(reason: "invalid eligibility JWS")
                        )

                        await expect {
                            try await transactionService.purchase(shown)
                        }.to(throwError(StoreKitError.productTermsChanged(
                            shown.storeProductId
                        )))
                        await expect {
                            try await transactionService.purchase(shown)
                        }.to(throwError(StoreKitError.productTermsChanged(
                            shown.storeProductId
                        )))
                        let tokenRequests = await introTokenProvider.requests()
                        expect(tokenRequests.count) == 2
                        expect(mockNativePurchaseAdapter.purchasedProducts.count) == 1
                        var fallback = try await resolver.resolve(
                            experienceVersionId: "version-invalid-trial",
                            authorization: authorization,
                            productId: "trial",
                            placementId: "paywall:invalid-trial",
                            productType: .autoRenewable,
                            appStoreProduct: native,
                            options: options
                        )
                        fallback.purchaseContext = mockProduct.purchaseContext
                        expect(fallback.hasFreeTrial) == false
                        expect(fallback.trialLabel) == ""
                        expect(fallback.introEligibilityTokenRequest).to(beNil())
                        mockNativePurchaseAdapter.configureVerifiedPurchase(productId: native.id)
                        _ = try await transactionService.purchase(fallback)
                        expect(mockNativePurchaseAdapter.purchasedProducts.count) == 2
                        expect(mockNativePurchaseAdapter.purchasedProducts.last?
                            .introductoryOfferEligibilityJWS).to(beNil())
                        let afterFallback = await introTokenProvider.requests()
                        expect(afterFallback.count) == 2
                    }

                    it("reconciles an already-owned product without completing purchase") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureAlreadyOwned()

                        _ = try await transactionService.purchase(mockProduct)

                        let reconciled = await mockTransactionObserver.syncCurrentEntitlementsCalled
                        expect(reconciled) == true
                        expect(eventSink.events.map(\.name)).toNot(
                            contain(SystemEventNames.purchaseCompleted)
                        )
                        expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.purchaseFailed
                        }.count) == 1
                    }

                    it("routes subscription replacement away from acquisition checkout") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureSubscriptionChangeRequired()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.subscriptionChangeRequired(
                            mockProduct.storeProductId
                        )))

                        expect(eventSink.events.map(\.name)).toNot(
                            contain(SystemEventNames.purchaseCompleted)
                        )
                    }

                    it("routes subscription replacement to the failure branch exactly once") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureSubscriptionChangeRequired()
                        let activeTransactionService = transactionService!
                        let activeEventSink = eventSink!
                        let retainedProduct = mockProduct!
                        let controller = await MainActor.run {
                            RecordingPurchaseExperienceViewController(
                                mockExperienceVersionId: "subscription-change",
                                products: [retainedProduct],
                                transactionService: activeTransactionService,
                                systemEventSink: activeEventSink
                            )
                        }

                        await MainActor.run {
                            controller.performPurchase(placementId: retainedProduct.placementId!)
                        }

                        await expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.purchaseFailed
                        }.count).toEventually(equal(1), timeout: .seconds(2))
                        let controllerFailures = await MainActor.run {
                            controller.emittedSystemEvents.filter {
                                $0.name == SystemEventNames.purchaseFailed
                            }.count
                        }
                        expect(controllerFailures) == 0
                    }
                }

                context("when the purchase is deferred (Ask-to-Buy / SCA)") {
                    it("stays pending and turns the outbox off when the pending transition is not durable") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()
                        let store = PendingTransitionFailureStore()
                        transactionService = TransactionService(
                            productService: mocks.productService,
                            transactionObserver: mockTransactionObserver,
                            pendingPurchaseStore: store,
                            dateProvider: dateProvider,
                            settings: settings,
                            eventSink: eventSink,
                            purchaseStorageScope: purchaseStorageScope,
                            identityService: identityService,
                            nativePurchaseAdapter: mockNativePurchaseAdapter,
                            featureService: featureService
                        )

                        // A failed write does not fail the checkout: it stays
                        // pending, and the outbox is off for the session.
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))
                        await expect {
                            await mockTransactionObserver.outboxCannotSaveCalls
                        }.toEventually(beGreaterThan(0), timeout: .seconds(2))

                        let retained = store.load().valueTreatingAbsentAsEmpty([:])!.values.first
                        expect(retained?.state) == .checkout
                        expect(retained?.commercialContext.placementId) == "placement"

                        // The physical checkout record is the only evidence
                        // that StoreKit accepted an Ask-to-Buy request when
                        // the state-transition write fails. It must remain
                        // recoverable beyond the short checkout retry window.
                        dateProvider.advance(
                            by: TransactionService.checkoutRecoveryTTL + 1
                        )
                        let recovery = await transactionService.checkoutRecoveryRecord(
                            appAccountToken: retained?.appAccountToken,
                            productId: mockProduct.storeProductId
                        )
                        expect(recovery?.commercialContext.placementId) == "placement"
                    }

                    it("retries after an abandoned checkout recovery window") {
                        settings.setPurchaseDelegate(nil)
                        let store = PendingPurchaseStore(
                            customStoragePath: pendingStorageURL,
                            scope: purchaseStorageScope
                        )
                        let abandoned = PendingPurchaseRecord(
                            scope: purchaseStorageScope,
                            distinctId: "test-user",
                            appAccountToken: purchaseStorageScope.appAccountToken(
                                distinctId: "test-user"
                            ),
                            commercialContext: mockProduct.purchaseContext!,
                            recordedAt: dateProvider.now(),
                            localEntitlementGrants: [],
                            state: .checkout
                        )
                        expect(store.save([
                            "test-user::\(mockProduct.storeProductId)": abandoned,
                        ])) == true
                        dateProvider.advance(
                            by: TransactionService.checkoutRecoveryTTL + 1
                        )
                        mockNativePurchaseAdapter.configureCancelled()
                        transactionService = makeTransactionService()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchaseCancelled))

                        expect(mockNativePurchaseAdapter.purchasedProducts).to(haveCount(1))
                        expect(store.load().valueTreatingAbsentAsEmpty([:])!).to(beEmpty())
                    }

                    it("rejects a second unresolved checkout for the same customer and product") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        var otherPlacement = mockProduct!
                        otherPlacement.purchaseContext = PurchaseCommercialContext(
                            offer: .journey(
                                release: mockProduct.purchaseContext!.release!,
                                placementId: "other-placement",
                                productId: mockProduct.productId
                            ),
                            storeProductId: mockProduct.storeProductId
                        )

                        await expect {
                            try await transactionService.purchase(otherPlacement)
                        }.to(throwError(StoreKitError.apiMisuse(
                            reason: "A purchase is already unresolved for this customer and product"
                        )))

                        let record = await pendingBinding(transactionService)
                        expect(record?.distinctId) == "test-user"
                        expect(record?.commercialContext.placementId) == "placement"
                    }

                    it("records the product so the observer can resolve it exactly once") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        // The deferred transaction later lands via
                        // Transaction.updates; the observer consumes the entry
                        // (exactly once) and emits $purchase_completed.
                        await expect {
                            await resolveDeferred(transactionService)
                        }.to(beTrue())
                        await expect {
                            await resolveDeferred(transactionService)
                        }.to(beFalse())
                    }

                    it("persists the marker so it survives a store reload (process kill)") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        // "Relaunch": a fresh service over the same storage
                        // still resolves the deferred purchase, exactly once.
                        let relaunched = makeTransactionService()
                        await expect {
                            await resolveDeferred(relaunched)
                        }.to(beTrue())
                        await expect {
                            await resolveDeferred(relaunched)
                        }.to(beFalse())

                        // Consumption is durable too: yet another relaunch
                        // must not see the already-consumed marker.
                        let relaunchedAgain = makeTransactionService()
                        await expect {
                            await resolveDeferred(relaunchedAgain)
                        }.to(beFalse())
                    }

                    it("expires an unresolved marker after the 30-day TTL") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        // Just inside the TTL: still resolvable.
                        dateProvider.advance(by: TransactionService.pendingPurchaseTTL - 1)
                        let insideTTL = makeTransactionService()
                        await expect {
                            await resolveDeferred(insideTTL)
                        }.to(beTrue())

                        // Re-record, then jump past the TTL: the stale marker
                        // must not resolve (a much later organic purchase is
                        // not the deferred one).
                        await expect {
                            try await insideTTL.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))
                        dateProvider.advance(by: TransactionService.pendingPurchaseTTL + 1)
                        let afterTTL = makeTransactionService()
                        await expect {
                            await resolveDeferred(afterTTL)
                        }.to(beFalse())
                    }

                    it("preserves the owner of an orphaned pending marker") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        // The binding keeps its own customer after the
                        // active customer changes, and only its own identity
                        // resolves it.
                        identityService.setDistinctId("different-customer")
                        let orphaned = await pendingBinding(transactionService)
                        expect(orphaned?.distinctId) == "test-user"
                        await expect {
                            await transactionService.retireCheckoutBinding(
                                named: "another-checkout"
                            )
                        }.to(beTrue())
                        await expect {
                            await pendingBinding(transactionService)?.distinctId
                        }.to(equal("test-user"))
                        await expect {
                            await resolveDeferred(transactionService)
                        }.to(beTrue())
                        await expect {
                            await pendingBinding(transactionService)
                        }.to(beNil())
                    }

                    it("resolves a unique deferred owner after the active customer changes") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        identityService.setDistinctId("customer-a")
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))
                        identityService.setDistinctId("customer-b")

                        let ownership = await transactionService
                            .pendingPurchaseOwnership(productId: mockProduct.storeProductId)
                        guard case .unique(let record) = ownership else {
                            fail("Expected one durable deferred owner")
                            return
                        }
                        expect(record.distinctId) == "customer-a"
                    }

                    it("refuses to guess when two customers deferred the same product") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configurePending()

                        identityService.setDistinctId("customer-a")
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))
                        identityService.setDistinctId("customer-b")
                        await expect {
                            try await transactionService.purchase(mockProduct)
                        }.to(throwError(StoreKitError.purchasePending))

                        let ownership = await transactionService
                            .pendingPurchaseOwnership(productId: mockProduct.storeProductId)
                        guard case .ambiguous = ownership else {
                            fail("Expected ambiguous deferred ownership")
                            return
                        }
                    }
                }

                /// A Nux Experience's purchase, through the SDK's store as
                /// the Experience reaches it: checkout takes the App Store
                /// product, names no Placement and no catalog Product, and
                /// is offered by the Experience's version. The oracle is the
                /// App Store id and the version written in the test.
                context("for a Nux Experience's version") {
                    var provider: MockStoreKitProductProvider!
                    let offeredByVersion3 = PurchaseOffer.nux(NuxPurchaseOffer(
                        experienceId: "exp_paywall",
                        experienceVersionId: "ver_paywall_3",
                        appPlatformId: "app_ios",
                        environment: "test"
                    ))

                    beforeEach {
                        provider = MockStoreKitProductProvider()
                        await provider.setProducts([mockAppStoreProduct])
                    }

                    it("opens checkout for the App Store product with no Placement, offered by its version") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureCancelled()
                        let version = try paywall()
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }

                        let status = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: version)

                        expect(status) == .cancelled
                        let checkout = mockNativePurchaseAdapter.purchasedProducts
                        expect(checkout).to(haveCount(1))
                        expect(checkout.first?.productId) == "com.test.product"
                        expect(checkout.first?.storeProductId) == "com.test.product"
                        expect(checkout.first?.placementId).to(beNil())
                        expect(checkout.first?.purchaseContext?.offer) == offeredByVersion3
                        expect(checkout.first?.purchaseContext?.storeProductId) == "com.test.product"
                        expect(checkout.first?.nativeCheckoutAppAccountToken)
                            == purchaseStorageScope.appAccountToken(distinctId: "test-user")
                    }

                    it("answers failed, and its $purchase_failed names no Placement and no catalog Product") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureFailed(StoreKitError.networkUnavailable)
                        let version = try paywall()
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }

                        let status = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: version)

                        expect(status) == .failed
                        let failed = eventSink.events.filter { $0.name == SystemEventNames.purchaseFailed }
                        expect(failed).to(haveCount(1))
                        expect(Set(failed.first?.properties?.keys.map { $0 } ?? []))
                            == ["store_product_id", "test_store", "error"]
                        expect(failed.first?.properties?["store_product_id"] as? String) == "com.test.product"
                    }

                    it("tracks no $purchase_failed for someone else when identify lands while checkout is open") {
                        let suspended = SuspendedNativePurchaseAdapter()
                        transactionService = TransactionService(
                            productService: mocks.productService,
                            transactionObserver: mockTransactionObserver,
                            pendingPurchaseStore: PendingPurchaseStore(
                                customStoragePath: pendingStorageURL,
                                scope: purchaseStorageScope
                            ),
                            dateProvider: dateProvider,
                            settings: settings,
                            eventSink: eventSink,
                            purchaseStorageScope: purchaseStorageScope,
                            identityService: identityService,
                            nativePurchaseAdapter: suspended,
                            featureService: featureService
                        )
                        settings.setPurchaseDelegate(nil)
                        let version = try paywall()
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        let store = nuxStore(provider)
                        let purchase = Task { await store.purchase(id: "com.test.product", for: her, from: version) }
                        guard await suspended.receivedProduct(within: 30) != nil else {
                            fail("the purchase never reached StoreKit")
                            await suspended.complete(.cancelled)
                            _ = await purchase.value
                            return
                        }

                        identityService.setDistinctId("someone-else")
                        await suspended.complete(.failed(StoreKitError.networkUnavailable))

                        let status = await purchase.value
                        expect(status) == .failed
                        expect(eventSink.events.map(\.name)).toNot(contain(SystemEventNames.purchaseFailed))
                    }

                    it("hands a purchase delegate the App Store product, and its purchased declaration names the version") {
                        mockPurchaseDelegate.configureForSuccess()
                        let version = try paywall()
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }

                        let status = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: version)

                        expect(status) == .completed
                        expect(mockPurchaseDelegate.purchaseCallCount) == 1
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.productId) == "com.test.product"
                        expect(mockPurchaseDelegate.lastPurchasedProduct?.placementId).to(beNil())
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .externalPurchased
                        expect(outcomes.first?.distinctId) == "test-user"
                        expect(outcomes.first?.experienceVersionId) == "ver_paywall_3"
                        expect(outcomes.first?.storeProductId) == "com.test.product"
                        expect(outcomes.first?.productId).to(beNil())
                        expect(outcomes.first?.placementId).to(beNil())
                    }

                    it("retries a checkout abandoned past the window from the same version, and refuses one from another") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.configureCancelled()
                        let version = try paywall()
                        let another = try paywall("ver_paywall_4")
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        _ = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: version)
                        guard let offered = mockNativePurchaseAdapter.purchasedProducts.first?.purchaseContext else {
                            return fail("no checkout opened")
                        }
                        expect(offered.offer) == offeredByVersion3
                        let pending = PendingPurchaseStore(
                            customStoragePath: pendingStorageURL,
                            scope: purchaseStorageScope
                        )
                        // A checkout of version 3's purchase the process
                        // never came back from, past the retry window.
                        func abandonCheckout() {
                            expect(pending.save([
                                "test-user::com.test.product": PendingPurchaseRecord(
                                    scope: purchaseStorageScope,
                                    distinctId: "test-user",
                                    appAccountToken: purchaseStorageScope.appAccountToken(
                                        distinctId: "test-user"
                                    ),
                                    commercialContext: offered,
                                    recordedAt: dateProvider.now(),
                                    localEntitlementGrants: [],
                                    state: .checkout
                                ),
                            ])) == true
                            dateProvider.advance(by: TransactionService.checkoutRecoveryTTL + 1)
                            transactionService = makeTransactionService()
                        }

                        abandonCheckout()
                        let retried = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: version)
                        expect(retried) == .cancelled
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(haveCount(2))

                        abandonCheckout()
                        let refused = await nuxStore(provider).purchase(id: "com.test.product", for: her, from: another)
                        expect(refused) == .failed
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(haveCount(2))
                        let kept = pending.load().valueTreatingAbsentAsEmpty([:])!.values.first
                        expect(kept?.commercialContext.offer) == offeredByVersion3
                    }
                }
            }

            describe("restore") {
                it("honors the Test Store restored outcome without prior purchases") {
                    let store = NuxieTestStore(granting: RecordingTestStoreGrants(answer: .failure(NuxieNetworkError.invalidResponse)))

                    let response = await store.restoreResponse(
                        for: .restored,
                        distinctId: "test-user"
                    )

                    guard case .restored = response.result else {
                        fail("Expected the Test Store restore to succeed")
                        return
                    }
                    expect(response.products).to(beEmpty())
                }

                it("uses the isolated Test Store restore surface") {
                    mockTestStore = MockNuxieTestStore()
                    transactionService = makeTransactionService()
                    settings.setPurchaseDelegate(nil)
                    await mockTestStore.setRestoreResponse(
                        NuxieTestStoreRestoreResponse(result: .restored)
                    )
                    let correlation = CommerceOutcomeCorrelation(
                        eventId: "00000000-0000-7000-8000-000000000704",
                        distinctId: "test-user"
                    )

                    await expect {
                        try await transactionService.restore(
                            outcomeCorrelation: correlation
                        )
                    }.toNot(throwError())

                    let restoreCalls = await mockTestStore.restoreCalls
                    expect(restoreCalls) == 1
                    let restoreDistinctIds = await mockTestStore.restoreDistinctIds
                    expect(restoreDistinctIds) == ["test-user"]
                    expect(mockNativePurchaseAdapter.restoreCallCount) == 0
                    expect(eventSink.routedEventIds) == [correlation.eventId]
                }

                /// A Nux Experience's restore and purchase are for its
                /// record's person. Identify or reset landing after the
                /// record asked and before the store call begins means she
                /// is no longer here: nothing is restored or bought for
                /// anyone. An anonymous person who signs in is still here
                /// (DECISIONS 952), and her restore runs as her signed-in
                /// self. The oracle is the Test Store's own record of what
                /// it was asked, and for whom.
                context("for a Nux Experience's person") {
                    beforeEach {
                        mockTestStore = MockNuxieTestStore()
                        await mockTestStore.setRestoreResponse(
                            NuxieTestStoreRestoreResponse(result: .restored)
                        )
                        transactionService = makeTransactionService()
                    }

                    it("refuses a restore that begins after identify named someone else") {
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.setDistinctId("someone-else")

                        await expect {
                            try await transactionService.restore(for: her)
                        }.to(throwError(StoreCallForPersonGone()))

                        let restoreCalls = await mockTestStore.restoreCalls
                        expect(restoreCalls) == 0
                        expect(mockPurchaseDelegate.restoreCalled).to(beFalse())
                        expect(mockNativePurchaseAdapter.restoreCallCount) == 0
                        expect(eventSink.routedEventIds).to(beEmpty())
                    }

                    it("refuses a restore that begins after a reset") {
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.reset(keepAnonymousId: true)

                        await expect {
                            try await transactionService.restore(for: her)
                        }.to(throwError(StoreCallForPersonGone()))

                        let restoreCalls = await mockTestStore.restoreCalls
                        expect(restoreCalls) == 0
                        expect(mockPurchaseDelegate.restoreCalled).to(beFalse())
                        expect(mockNativePurchaseAdapter.restoreCallCount) == 0
                        expect(eventSink.routedEventIds).to(beEmpty())
                    }

                    it("restores for an anonymous person who signed in before it began, as her signed-in self") {
                        identityService.reset(keepAnonymousId: true)
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.signIn("signed-in-user")

                        await expect {
                            try await transactionService.restore(for: her)
                        }.toNot(throwError())

                        let restoreDistinctIds = await mockTestStore.restoreDistinctIds
                        expect(restoreDistinctIds) == ["signed-in-user"]
                    }

                    it("refuses a purchase that begins after identify named someone else") {
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.setDistinctId("someone-else")

                        await expect {
                            try await transactionService.purchase(mockProduct, for: her)
                        }.to(throwError(StoreCallForPersonGone()))

                        let purchaseCalls = await mockTestStore.purchaseCalls
                        expect(purchaseCalls) == 0
                        expect(mockPurchaseDelegate.purchaseCallCount) == 0
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                        expect(eventSink.routedEventIds).to(beEmpty())
                    }

                    it("refuses a purchase that begins after a reset") {
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.reset(keepAnonymousId: true)

                        await expect {
                            try await transactionService.purchase(mockProduct, for: her)
                        }.to(throwError(StoreCallForPersonGone()))

                        let purchaseCalls = await mockTestStore.purchaseCalls
                        expect(purchaseCalls) == 0
                        expect(mockPurchaseDelegate.purchaseCallCount) == 0
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                        expect(eventSink.routedEventIds).to(beEmpty())
                    }

                    it("buys for an anonymous person who signed in before it began, as her signed-in self") {
                        identityService.reset(keepAnonymousId: true)
                        guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                        identityService.signIn("signed-in-user")

                        await expect {
                            try await transactionService.purchase(mockProduct, for: her)
                        }.toNot(throwError())

                        let purchaseDistinctIds = await mockTestStore.purchaseDistinctIds
                        expect(purchaseDistinctIds) == ["signed-in-user"]
                    }

                    it("answers failed for a restore or purchase that begins once she is gone, each way") {
                        let changes: [(String, (MockIdentityService) -> Void)] = [
                            ("identify", { $0.setDistinctId("someone-else-\(UUID().uuidString)") }),
                            ("reset", { $0.reset(keepAnonymousId: true) }),
                        ]
                        let version = try paywall()
                        for (name, change) in changes {
                            let provider = MockStoreKitProductProvider()
                            await provider.setProducts([mockAppStoreProduct])
                            let store = nuxStore(provider)
                            guard let her = identityService.distinctIdAndPerson().person else { return fail("no person is here") }
                            change(identityService)

                            let restored = await store.restore(for: her)
                            let bought = await store.purchase(id: mockAppStoreProduct.id, for: her, from: version)

                            expect(restored).to(equal(.failed), description: name)
                            expect(bought).to(equal(.failed), description: name)
                        }
                        let restoreCalls = await mockTestStore.restoreCalls
                        expect(restoreCalls) == 0
                        let purchaseCalls = await mockTestStore.purchaseCalls
                        expect(purchaseCalls) == 0
                        expect(mockPurchaseDelegate.purchaseCallCount) == 0
                        expect(mockNativePurchaseAdapter.purchasedProducts).to(beEmpty())
                        expect(eventSink.routedEventIds).to(beEmpty())
                    }

                    it("maps StoreKit introductory offers and eligibility into NuxStoreProduct") {
                        let noOffer = MockStoreProduct(
                            id: "com.test.no-offer",
                            displayName: "No Offer",
                            price: 59.99,
                            displayPrice: "$59.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .year),
                            introductoryTerms: nil,
                            eligibleForIntroOffer: false
                        )
                        let freeTrial = MockStoreProduct(
                            id: "com.test.free-trial",
                            displayName: "Free Trial",
                            price: 59.99,
                            displayPrice: "$59.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .year),
                            introductoryTerms: StoreProduct.IntroductoryTerms(
                                price: "$0.00",
                                period: .week,
                                periodCount: 1,
                                cycles: 1,
                                paymentMode: .freeTrial,
                                trialPeriodText: "1 week"
                            ),
                            eligibleForIntroOffer: true
                        )
                        let payAsYouGo = MockStoreProduct(
                            id: "com.test.pay-as-you-go",
                            displayName: "Pay As You Go",
                            price: 9.99,
                            displayPrice: "$9.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .month),
                            introductoryTerms: StoreProduct.IntroductoryTerms(
                                price: "$0.99",
                                period: .month,
                                periodCount: 1,
                                cycles: 3,
                                paymentMode: .payAsYouGo,
                                trialPeriodText: "3 months"
                            ),
                            eligibleForIntroOffer: true
                        )
                        let payUpFront = MockStoreProduct(
                            id: "com.test.pay-up-front",
                            displayName: "Pay Up Front",
                            price: 59.99,
                            displayPrice: "$59.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .year),
                            introductoryTerms: StoreProduct.IntroductoryTerms(
                                price: "$9.99",
                                period: .month,
                                periodCount: 6,
                                cycles: 1,
                                paymentMode: .payUpFront,
                                trialPeriodText: "6 months"
                            ),
                            eligibleForIntroOffer: true
                        )
                        let ineligible = MockStoreProduct(
                            id: "com.test.ineligible",
                            displayName: "Ineligible Trial",
                            price: 59.99,
                            displayPrice: "$59.99",
                            productType: .autoRenewable,
                            subscriptionPeriod: SubscriptionPeriod(value: 1, unit: .year),
                            introductoryTerms: StoreProduct.IntroductoryTerms(
                                price: "$0.00",
                                period: .week,
                                periodCount: 1,
                                cycles: 1,
                                paymentMode: .freeTrial,
                                trialPeriodText: "1 week"
                            ),
                            eligibleForIntroOffer: false
                        )

                        let provider = MockStoreKitProductProvider()
                        await provider.setProducts([noOffer, freeTrial, payAsYouGo, payUpFront, ineligible])
                        let store = nuxStore(provider)

                        let gotNoOffer = try await store.product(id: "com.test.no-offer")
                        expect(gotNoOffer?.offer).to(beNil())

                        let gotFreeTrial = try await store.product(id: "com.test.free-trial")
                        expect(gotFreeTrial?.offer) == NuxStoreOffer(
                            kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: true)

                        let gotPayAsYouGo = try await store.product(id: "com.test.pay-as-you-go")
                        expect(gotPayAsYouGo?.offer) == NuxStoreOffer(
                            kind: .payAsYouGo, price: "$0.99", period: "month", units: 1, periods: 3, eligible: true)

                        let gotPayUpFront = try await store.product(id: "com.test.pay-up-front")
                        expect(gotPayUpFront?.offer) == NuxStoreOffer(
                            kind: .payUpFront, price: "$9.99", period: "month", units: 6, periods: 1, eligible: true)

                        let gotIneligible = try await store.product(id: "com.test.ineligible")
                        expect(gotIneligible?.offer) == NuxStoreOffer(
                            kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: false)
                    }
                }

                it("gives Test Store restore precedence over a purchase delegate") {
                    mockTestStore = MockNuxieTestStore()
                    await mockTestStore.setRestoreResponse(
                        NuxieTestStoreRestoreResponse(result: .restored)
                    )
                    transactionService = makeTransactionService()

                    await expect {
                        try await transactionService.restore()
                    }.toNot(throwError())

                    let restoreCalls = await mockTestStore.restoreCalls
                    expect(restoreCalls) == 1
                    expect(mockPurchaseDelegate.restoreCalled).to(beFalse())
                    expect(mockNativePurchaseAdapter.restoreCallCount) == 0
                    let committed = await mockTransactionObserver.committedOutcomes
                    expect(committed).to(beEmpty())
                }

                context("with purchase delegate configured") {
                    it("commits restore as an external declaration without scanning StoreKit") {
                        mockPurchaseDelegate.restoreResult = .restored
                        
                        await expect {
                            try await transactionService.restore()
                        }.toNot(throwError())
                        
                        expect(mockPurchaseDelegate.restoreCalled).to(beTrue())
                        let scanned = await mockTransactionObserver
                            .syncCurrentEntitlementsCalled
                        expect(scanned) == false
                        expect(mockNativePurchaseAdapter.restoreCallCount) == 0
                        let evidence = await mockTransactionObserver.recordedPurchaseIds
                        expect(evidence).to(beEmpty())
                        let outcomes = await mockTransactionObserver.committedOutcomes
                        expect(outcomes).to(haveCount(1))
                        expect(outcomes.first?.kind) == .externalRestored
                        expect(outcomes.first?.source) == "external_delegate"
                        expect(outcomes.first?.operationId).toNot(beNil())
                        expect(outcomes.first?.distinctId) == "test-user"
                        expect(outcomes.first?.testStore) == false
                    }
                    
                    it("should handle no purchases to restore") {
                        mockPurchaseDelegate.configureForNoPurchases()
                        
                        let result = try await transactionService.restore()
                        guard case .noPurchases = result else {
                            fail("Expected the public no-purchases outcome")
                            return
                        }
                        
                        expect(mockPurchaseDelegate.restoreCalled).to(beTrue())
                        expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.restoreNoPurchases
                        }.count) == 1
                    }
                    
                    it("should throw restoreFailed when restore fails") {
                        let error = StoreKitError.networkUnavailable
                        mockPurchaseDelegate.restoreResult = .failed(error)
                        
                        await expect {
                            try await transactionService.restore()
                        }.to(throwError())
                        
                        expect(mockPurchaseDelegate.restoreCalled).to(beTrue())
                        expect(eventSink.events.map(\.name).filter {
                            $0 == SystemEventNames.restoreFailed
                        }.count) == 1
                    }
                }
                
                context("without purchase delegate configured") {
                    it("restores with native StoreKit") {
                        settings.setPurchaseDelegate(nil)
                        mockNativePurchaseAdapter.restoreResult = .restored
                        
                        await expect {
                            try await transactionService.restore()
                        }.toNot(throwError())

                        expect(mockNativePurchaseAdapter.restoreCallCount) == 1
                    }
                }
            }
        }
    }
}
