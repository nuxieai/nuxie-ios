import Foundation
import XCTest
@testable import Nuxie
#if SWIFT_PACKAGE
@testable import NuxieTestSupport
#endif

final class RecoverySyncAPI: PurchaseSynchronizing, @unchecked Sendable {
    private let lock = NSLock()
    private var customers: [String] = []
    let succeeds: Bool

    init(succeeds: Bool) { self.succeeds = succeeds }

    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        lock.withLock { customers.append(distinctId) }
        if !succeeds { throw URLError(.notConnectedToInternet) }
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: nil,
            error: nil
        )
    }

    var recordedCustomers: [String] { lock.withLock { customers } }
}

private actor ControlledConcurrentRecoverySyncAPI: PurchaseSynchronizing {
    private var customers: [String] = []
    private var firstRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var cancelled = false

    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        customers.append(distinctId)
        let requestWaiters = firstRequestWaiters
        firstRequestWaiters.removeAll()
        requestWaiters.forEach { $0.resume() }
        await withTaskCancellationHandler {
            if !released {
                await withCheckedContinuation { continuation in
                    releaseWaiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: nil,
            error: nil
        )
    }

    func waitForFirstRequest() async {
        guard customers.isEmpty else { return }
        await withCheckedContinuation { continuation in
            firstRequestWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForCancellation() async {
        guard !cancelled else { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters.append(continuation)
        }
    }

    private func recordCancellation() {
        cancelled = true
        let waiters = cancellationWaiters
        cancellationWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func recordedCustomers() -> [String] { customers }

    func waitForRequestCount(
        _ count: Int,
        timeoutNanoseconds: UInt64 = 500_000_000
    ) async -> Bool {
        if customers.count >= count { return true }
        try? await Task.sleep(nanoseconds: timeoutNanoseconds)
        return customers.count >= count
    }
}

private actor SequencedRecoverySyncAPI: PurchaseSynchronizing {
    private var results: [Bool]
    private var requestCount = 0

    init(results: [Bool]) { self.results = results }

    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        _ = distinctId
        requestCount += 1
        let succeeds = results.isEmpty ? true : results.removeFirst()
        return PurchaseResponse(
            success: succeeds,
            customerId: distinctId,
            features: nil,
            error: succeeds ? nil : "temporary failure"
        )
    }

    func requests() -> Int { requestCount }
}

private actor ShutdownControlledSyncAPI: PurchaseSynchronizing {
    private var started = false
    private var cancelled = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestContinuation: CheckedContinuation<Void, Error>?
    private var requestCount = 0

    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        requestCount += 1
        if requestCount > 1 {
            return PurchaseResponse(
                success: true,
                customerId: distinctId,
                features: nil,
                error: nil
            )
        }
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    requestContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelRequest() }
        }
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: nil,
            error: nil
        )
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func waitForCancellation() async -> Bool {
        for _ in 0..<20 {
            if cancelled { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return cancelled
    }

    func release() {
        requestContinuation?.resume()
        requestContinuation = nil
    }

    func requests() -> Int { requestCount }

    private func cancelRequest() {
        cancelled = true
        requestContinuation?.resume(throwing: CancellationError())
        requestContinuation = nil
    }
}

final class RecoveryEventSink: SystemEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(name: String, properties: [String: Any]?)] = []
    private var routedCaptures = 0
    private var captureOnlyCaptures = 0

    func emit(_ name: String, properties: [String: Any]?) {
        lock.withLock { storage.append((name, properties)) }
    }

    func capture(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        lock.withLock {
            routedCaptures += 1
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
        lock.withLock { storage }
    }
    var routedCaptureCount: Int { lock.withLock { routedCaptures } }
    var captureOnlyCount: Int { lock.withLock { captureOnlyCaptures } }
}

private final class ControlledRecoveryEventSink:
    SystemEventSink,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var captureSucceeds: Bool
    private var captured: [(name: String, eventId: String)] = []
    private var capturedOnly: [(name: String, eventId: String)] = []
    private var attemptedEventIds: [String] = []
    private var routedAttempts = 0
    private var captureOnlyAttempts = 0

    init(captureSucceeds: Bool) {
        self.captureSucceeds = captureSucceeds
    }

    func emit(_ name: String, properties: [String: Any]?) {}

    func capture(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        lock.withLock {
            routedAttempts += 1
            attemptedEventIds.append(request.eventId)
            guard captureSucceeds else { return false }
            captured.append((request.name, request.eventId))
            return true
        }
    }

    func captureOnly(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        return lock.withLock {
            captureOnlyAttempts += 1
            attemptedEventIds.append(request.eventId)
            guard captureSucceeds else { return false }
            capturedOnly.append((request.name, request.eventId))
            return true
        }
    }

    func setCaptureSucceeds(_ succeeds: Bool) {
        lock.withLock { captureSucceeds = succeeds }
    }

    var captures: [(name: String, eventId: String)] {
        lock.withLock { captured + capturedOnly }
    }

    var routedCaptureCount: Int { lock.withLock { captured.count } }
    var captureOnlyCount: Int { lock.withLock { capturedOnly.count } }
    var routedAttemptCount: Int { lock.withLock { routedAttempts } }
    var captureOnlyAttemptCount: Int { lock.withLock { captureOnlyAttempts } }
    var attemptedCompletionEventIds: [String] {
        lock.withLock { attemptedEventIds }
    }
}

private final class DurableEventLogSink: SystemEventSink, Sendable {
    private let eventLog: EventLog

    init(eventLog: EventLog) { self.eventLog = eventLog }

    func emit(_ name: String, properties: [String: Any]?) {}

    func capture(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        await captureOnly(request)
    }

    func captureOnly(
        _ request: StableSystemEventCaptureRequest
    ) async -> Bool {
        await eventLog.captureSystemEvent(
            request.name,
            properties: request.properties,
            eventId: request.eventId,
            distinctId: request.distinctId
        ) != nil
    }
}

private final class ControlledTransactionEvidenceStore:
    TransactionEvidenceStoreProtocol,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var entries: [String: StoredTransactionEvidence]
    private var saveSucceeds: Bool

    init(
        entries: [String: StoredTransactionEvidence],
        saveSucceeds: Bool
    ) {
        self.entries = entries
        self.saveSucceeds = saveSucceeds
    }

    func load() -> StoreReadResult<[String: StoredTransactionEvidence]> {
        lock.withLock { .value(entries) }
    }

    func save(_ entries: [String: StoredTransactionEvidence]) -> Bool {
        lock.withLock {
            guard saveSucceeds else { return false }
            self.entries = entries
            return true
        }
    }

    func setSaveSucceeds(_ succeeds: Bool) {
        lock.withLock { saveSucceeds = succeeds }
    }
}

actor FinishCounter {
    private var value = 0
    func increment() { value += 1 }
    func count() -> Int { value }
}

private actor SuspendedProductAuthority {
    private var resolution: ActiveProductEvidenceAuthorityResolution = .unavailable

    func set(_ resolution: ActiveProductEvidenceAuthorityResolution) {
        self.resolution = resolution
    }

    func resolve(_ productId: String) -> ActiveProductEvidenceAuthorityResolution {
        _ = productId
        return resolution
    }
}

actor RecoveryTransactionSourceProbe {
    private var unfinished: [StoreTransactionRecoveryItem] = []
    private var currentEntitlements: [StoreTransactionRecoveryItem] = []
    private var unfinishedReads = 0
    private var currentEntitlementReads = 0

    func setUnfinished(_ items: [StoreTransactionRecoveryItem]) {
        unfinished = items
    }

    func setCurrentEntitlements(_ items: [StoreTransactionRecoveryItem]) {
        currentEntitlements = items
    }

    func unfinishedItems() -> [StoreTransactionRecoveryItem] {
        unfinishedReads += 1
        return unfinished
    }
    func currentEntitlementItems() -> [StoreTransactionRecoveryItem] {
        currentEntitlementReads += 1
        return currentEntitlements
    }

    func readCounts() -> (unfinished: Int, currentEntitlements: Int) {
        (unfinishedReads, currentEntitlementReads)
    }
}

private actor AsyncCallCounter {
    private var value = 0
    func increment() { value += 1 }
    func count() -> Int { value }
}

actor RecoveryFeatureRecorder: FeatureServiceProtocol {
    private var suspendPurchaseUpdate = false
    private var purchaseUpdateStarted = false
    private var purchaseUpdateWaiters: [CheckedContinuation<Void, Never>] = []
    private var purchaseUpdateRelease: [CheckedContinuation<Void, Never>] = []
    private var completedPurchaseUpdates = 0

    func getCached(featureId: String, entityId: String?) async -> FeatureAccess? {
        nil
    }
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
        _ = features
        _ = distinctId
        purchaseUpdateStarted = true
        let waiters = purchaseUpdateWaiters
        purchaseUpdateWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if suspendPurchaseUpdate {
            await withCheckedContinuation { purchaseUpdateRelease.append($0) }
        }
        completedPurchaseUpdates += 1
    }
    func suspendNextPurchaseUpdate() { suspendPurchaseUpdate = true }

    func waitForPurchaseUpdate() async {
        guard !purchaseUpdateStarted else { return }
        await withCheckedContinuation { purchaseUpdateWaiters.append($0) }
    }

    func releasePurchaseUpdate() {
        suspendPurchaseUpdate = false
        let waiters = purchaseUpdateRelease
        purchaseUpdateRelease.removeAll()
        waiters.forEach { $0.resume() }
    }

    func purchaseUpdateCount() -> Int { completedPurchaseUpdates }
}

private final class FeaturePurchaseSyncAPI: PurchaseSynchronizing, Sendable {
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let distinctId = request.distinctId
        return PurchaseResponse(
            success: true,
            customerId: distinctId,
            features: [
                PurchaseFeature(
                    id: "feature-1",
                    extId: "pro",
                    type: .boolean,
                    allowed: true,
                    balance: nil,
                    unlimited: false
                ),
            ],
            error: nil
        )
    }
}

private final class FailingPendingPurchaseStore:
    PendingPurchaseStoreProtocol,
    @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: PendingPurchaseRecord]

    init(entries: [String: PendingPurchaseRecord]) {
        self.entries = entries
    }

    func load() -> StoreReadResult<[String: PendingPurchaseRecord]> {
        lock.withLock { .value(entries) }
    }

    func save(_: [String: PendingPurchaseRecord]) -> Bool { false }
}

private final class RecoveryDeletionFailureStore:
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
            guard !entries.isEmpty else { return false }
            self.entries = entries
            return true
        }
    }
}

final class PurchaseRecoveryScopeTests: XCTestCase {
    private func commercialContext() -> PurchaseCommercialContext {
        PurchaseCommercialContext(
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
                    descriptorSHA256: String(repeating: "b", count: 64)
                ),
                placementId: "placement-1",
                productId: "product-1"
            ),
            storeProductId: "store-product-1",
            displayPrice: "$9.99",
            price: 9.99
        )
    }

    /// A checkout binding is matched only by a purchase the store did not
    /// already own when that checkout began. A purchase of the same product
    /// from before the checkout (an unfinished one StoreKit delivers again,
    /// say) never takes the binding, so it never reports that checkout's
    /// completion, and the checkout keeps its binding.
    func testPurchaseFromBeforeACheckoutNeverTakesItsBinding() async throws {
        let mocks = MockFactory.shared
        let clock = MockDateProvider()
        let identity = MockIdentityService()
        identity.setDistinctId("buyer")
        let scope = PurchaseStorageScope.testFixture
        let token = scope.appAccountToken(distinctId: "buyer")
        let pending = InMemoryPendingPurchaseStore()
        XCTAssertTrue(pending.save(["buyer::store-product-1": PendingPurchaseRecord(
            scope: scope,
            distinctId: "buyer",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: clock.now(),
            localEntitlementGrants: [],
            state: .checkout,
            checkoutCompletionEventId: "checkout-completion",
            priorOriginalTransactionIds: ["earlier-original"]
        )]))
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "binding-test"))
        let sink = RecoveryEventSink()
        let store = InMemoryTransactionEvidenceStore()
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: settings,
            eventSink: sink,
            transactionServiceProvider: { box.get() },
            evidenceStore: store,
            purchaseStorageScope: scope,
            dateProvider: clock,
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        box.set(TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: pending,
            dateProvider: clock,
            settings: settings,
            eventSink: sink,
            purchaseStorageScope: scope,
            identityService: identity
        ))
        addTeardownBlock { await observer.stopListening() }

        // The same customer bought the same product before the checkout
        // began, so the store held it then, and StoreKit delivers that
        // purchase now.
        let earlier = VerifiedStoreTransactionUpdate(
            transactionId: "earlier-transaction",
            originalTransactionId: "earlier-original",
            productId: "store-product-1",
            appAccountToken: token,
            isRevoked: false,
            isUpgraded: false,
            finish: {}
        )
        let result = await observer.handleVerifiedTransaction(
            earlier,
            jwsRepresentation: "earlier-jws",
            source: .startupRecovery
        )
        _ = await result.syncTask?.value

        XCTAssertEqual(
            sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0,
            "an older purchase never reports the checkout's completion"
        )
        XCTAssertNil(store.load().valueTreatingAbsentAsEmpty([:])?["earlier-transaction"]?.commercialContext)
        XCTAssertNotNil(
            pending.load().valueTreatingAbsentAsEmpty([:])?["buyer::store-product-1"],
            "the checkout keeps its binding for its own purchase"
        )
    }

    /// App Review buys with a Sandbox account against the release build, so
    /// a live key's purchase can be a StoreKit Sandbox one. The server admits
    /// it but keeps it out of revenue, fees and conversions; the checkout's
    /// $purchase_completed says so with store_environment "sandbox", and only
    /// in that case.
    func testLiveKeySandboxCheckoutCompletionCarriesSandboxStoreEnvironment() async throws {
        let completion = try await checkoutCompletion(keyMode: "production", storeKitEnvironment: "Sandbox")
        XCTAssertEqual(completion["store_environment"] as? String, "sandbox")
    }

    func testLiveKeyProductionCheckoutCompletionCarriesNoStoreEnvironment() async throws {
        let completion = try await checkoutCompletion(keyMode: "production", storeKitEnvironment: "Production")
        XCTAssertNil(completion["store_environment"])
    }

    func testTestKeySandboxCheckoutCompletionCarriesNoStoreEnvironment() async throws {
        let completion = try await checkoutCompletion(keyMode: "development", storeKitEnvironment: "Sandbox")
        XCTAssertNil(completion["store_environment"])
    }

    /// A checkout whose outbox cannot save still completes in the session,
    /// and its completion still says it was a Sandbox purchase.
    func testLiveKeySandboxCheckoutCompletionWithTheOutboxOffCarriesSandboxStoreEnvironment() async throws {
        let completion = try await checkoutCompletion(
            keyMode: "production",
            storeKitEnvironment: "Sandbox",
            evidenceStore: ControlledTransactionEvidenceStore(entries: [:], saveSucceeds: false)
        )
        XCTAssertEqual(completion["store_environment"] as? String, "sandbox")
    }

    /// The properties of the one $purchase_completed a checkout reports, for
    /// a key of `keyMode` and a signed transaction StoreKit dates in
    /// `storeKitEnvironment`.
    private func checkoutCompletion(
        keyMode: String,
        storeKitEnvironment: String,
        evidenceStore: TransactionEvidenceStoreProtocol = InMemoryTransactionEvidenceStore()
    ) async throws -> [String: Any] {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("buyer")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "store-environment-app",
            environment: keyMode,
            storeEnvironment: .appStore
        )
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "store-environment-test"))
        let sink = RecoveryEventSink()
        let adapter = MockNativeStoreKitPurchaseAdapter()
        let payload = Data(#"{"environment":"\#(storeKitEnvironment)"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        adapter.configureVerifiedPurchase(
            transactionJws: "eyJhbGciOiJFUzI1NiJ9.\(payload).signature",
            transactionId: "environment-transaction",
            originalTransactionId: "environment-original",
            productId: "store-product-1"
        )
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: settings,
            eventSink: sink,
            transactionServiceProvider: { box.get() },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: sink,
            purchaseStorageScope: scope,
            identityService: identity,
            nativePurchaseAdapter: adapter
        )
        box.set(service)
        addTeardownBlock { await observer.stopListening() }

        let native = MockStoreProduct(id: "store-product-1", displayName: "Subscription",
            description: "Subscription", price: 9.99, displayPrice: "$9.99")
        var product = StoreProduct(productId: "product-1", storeProductId: native.id,
            placementId: "placement-1", name: native.displayName, description: native.description,
            price: native.displayPrice, period: nil, productType: native.productType, appStoreProduct: native)
        product.purchaseContext = commercialContext()
        let result = try await service.purchase(product)
        _ = await result.syncTask?.value

        let completions = sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }
        XCTAssertEqual(completions.count, 1)
        return try XCTUnwrap(completions.first?.properties)
    }

    /// The checkout records what the store already holds for its product, so
    /// a renewal of a subscription the customer already had, dated after the
    /// checkout began, never takes the checkout's binding: a renewal shares
    /// its subscription's original transaction id.
    func testRenewalOfAnOwnedSubscriptionNeverTakesACheckoutBinding() async throws {
        let mocks = MockFactory.shared
        let clock = MockDateProvider()
        let identity = MockIdentityService()
        identity.setDistinctId("buyer")
        let scope = PurchaseStorageScope.testFixture
        let token = scope.appAccountToken(distinctId: "buyer")
        let pending = InMemoryPendingPurchaseStore()
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "binding-test"))
        let sink = RecoveryEventSink()
        let store = InMemoryTransactionEvidenceStore()
        let adapter = MockNativeStoreKitPurchaseAdapter()
        adapter.heldOriginalTransactionIdsByProduct = ["store-product-1": ["owned-original"]]
        adapter.configurePending()
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: identity,
                profile: mocks.profileService,
                dateProvider: clock,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: identity,
            settings: settings,
            eventSink: sink,
            transactionServiceProvider: { box.get() },
            evidenceStore: store,
            purchaseStorageScope: scope,
            dateProvider: clock,
            unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: { [] }
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: pending,
            dateProvider: clock,
            settings: settings,
            eventSink: sink,
            purchaseStorageScope: scope,
            identityService: identity,
            nativePurchaseAdapter: adapter
        )
        box.set(service)
        addTeardownBlock { await observer.stopListening() }

        // The checkout waits for approval, so its binding stays.
        let native = MockStoreProduct(id: "store-product-1", displayName: "Subscription",
            description: "Subscription", price: 9.99, displayPrice: "$9.99")
        var product = StoreProduct(productId: "product-1", storeProductId: native.id,
            placementId: "placement-1", name: native.displayName, description: native.description,
            price: native.displayPrice, period: nil, productType: native.productType, appStoreProduct: native)
        product.purchaseContext = commercialContext()
        do {
            _ = try await service.purchase(product)
            XCTFail("the checkout waits for approval")
        } catch StoreKitError.purchasePending {}
        XCTAssertNotNil(pending.load().valueTreatingAbsentAsEmpty([:])?["buyer::store-product-1"])

        // The subscription the customer already had renews after the
        // checkout began.
        let renewal = VerifiedStoreTransactionUpdate(
            transactionId: "renewal-transaction",
            originalTransactionId: "owned-original",
            productId: "store-product-1",
            appAccountToken: token,
            isRevoked: false,
            isUpgraded: false,
            finish: {}
        )
        let result = await observer.handleVerifiedTransaction(
            renewal,
            jwsRepresentation: "renewal-jws",
            source: .transactionStream
        )
        _ = await result.syncTask?.value

        XCTAssertEqual(
            sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0,
            "a renewal never reports the checkout's completion"
        )
        XCTAssertNil(store.load().valueTreatingAbsentAsEmpty([:])?["renewal-transaction"]?.commercialContext)
        XCTAssertNotNil(
            pending.load().valueTreatingAbsentAsEmpty([:])?["buyer::store-product-1"],
            "the checkout keeps its binding for its own purchase"
        )
    }

    func testOrdinaryRestoreRefreshesAlreadySyncedCurrentSubscription() async throws {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("restore-owner")
        let scope = PurchaseStorageScope.testFixture
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "restore-test"))
        let features = FeatureService(api: mocks.nuxieApi, identity: identity,
            profile: mocks.profileService, dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(), cacheTTL: 300)
        let evidence = StoredTransactionEvidence(scope: scope, transactionJws: "",
            transactionId: "retained-subscription", originalTransactionId: "original-subscription",
            productId: "store-product-1", distinctId: "restore-owner",
            recordedAt: mocks.dateProvider.now(), isRevoked: false,
            commercialContext: { var context = commercialContext(); context.journeyId = "completed-journey"; return context }(),
            completionDeliveredAt: mocks.dateProvider.now(),
            answeredAt: mocks.dateProvider.now().addingTimeInterval(-600))
        let store = ControlledTransactionEvidenceStore(entries: [evidence.transactionId: evidence], saveSucceeds: true)
        let api = RestoreRefreshAPI()
        let sink = RecoveryEventSink()
        let adapter = MockNativeStoreKitPurchaseAdapter()
        adapter.restoreResult = .restored
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(api: api, features: features, identity: identity,
            settings: settings, eventSink: sink, transactionServiceProvider: { box.get() },
            evidenceStore: store, purchaseStorageScope: scope, dateProvider: mocks.dateProvider,
            unfinishedRecoveryTransactions: { [] }, currentEntitlementRecoveryTransactions: {
                [StoreTransactionRecoveryItem(update: VerifiedStoreTransactionUpdate(
                    transactionId: "retained-subscription", originalTransactionId: "original-subscription",
                    productId: "store-product-1", appAccountToken: scope.appAccountToken(distinctId: "restore-owner"),
                    isRevoked: false, isUpgraded: false, finish: {}), jwsRepresentation: "current-verified-jws")]
            })
        let service = TransactionService(productService: mocks.productService, transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(), dateProvider: mocks.dateProvider,
            settings: settings, eventSink: sink, purchaseStorageScope: scope, identityService: identity,
            nativePurchaseAdapter: adapter, featureService: features)
        box.set(service)
        addTeardownBlock { await observer.stopListening() }
        XCTAssertNotNil(store.load().valueTreatingAbsentAsEmpty([:])?[evidence.transactionId]?.answeredAt)
        // The previous backend grant is absent, but StoreKit still verifies ownership.
        let before = await features.getCached(featureId: "pro", entityId: nil)
        XCTAssertNotEqual(before?.allowed, true)
        _ = try await service.restore()
        XCTAssertEqual(api.calls, 1)
        let refreshed = await features.getCached(featureId: "pro", entityId: nil)
        XCTAssertEqual(refreshed?.allowed, true)
        // Another ordinary restore sends again: an acceptance earlier in the
        // session never stands in for a send. The answered entry is only the
        // purchase's record, so the commit sends nothing and the Restore
        // claim is admitted and sent itself, as a refresh.
        await features.clearCache()
        _ = try await service.restore()
        XCTAssertEqual(api.calls, 2)
        XCTAssertEqual(api.requests, [
            .init(jwt: "current-verified-jws", distinctId: "restore-owner"),
            .init(jwt: "current-verified-jws", distinctId: "restore-owner")
        ])
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.purchaseSynced }.count, 0)
        XCTAssertEqual(sink.routedCaptureCount, 0)
        let refreshedAgain = await features.getCached(featureId: "pro", entityId: nil)
        XCTAssertEqual(refreshedAgain?.allowed, true)
        XCTAssertTrue(adapter.purchasedProducts.isEmpty)
        XCTAssertEqual(adapter.restoreCallCount, 2)
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0)
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.restoreCompleted }.count, 2)
        identity.setDistinctId("another-owner")
        await features.handleUserChange(from: "restore-owner", to: "another-owner")
        api.refuse("another-owner")
        do {
            _ = try await service.restore()
            XCTFail("A Restore the server refuses must not report restored")
        } catch StoreKitError.restoreFailed(let underlying) {
            XCTAssertEqual(underlying as? RestoreClaimError, .ownedByAnotherAccount)
        }
        // Another customer's local record does not decide the Restore: the
        // receipt is sent for the restoring customer and the server answers.
        XCTAssertEqual(api.calls, 3)
        XCTAssertEqual(api.requests.last, .init(jwt: "current-verified-jws", distinctId: "another-owner"))
        let otherOwnerAccess = await features.getCached(featureId: "pro", entityId: nil)
        XCTAssertNotEqual(otherOwnerAccess?.allowed, true)
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.restoreCompleted }.count, 2)
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.restoreFailed }.count, 1)
        XCTAssertEqual(sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0)
    }

    func testRestoreMovesAnotherCustomersRecordedPurchaseWhenTheServerAllows() async throws {
        let api = RestoreRefreshAPI()
        let harness = makeRestoreRefreshHarness(api: api)
        harness.identity.setDistinctId("signed-in-restorer")
        await harness.features.handleUserChange(from: "restore-owner", to: "signed-in-restorer")

        let result = try await harness.service.restore()

        XCTAssertEqual(result, .restored)
        XCTAssertEqual(api.requests, [.init(jwt: "current-jws-1", distinctId: "signed-in-restorer")])
        let access = await harness.features.getCached(featureId: "pro", entityId: nil)
        XCTAssertEqual(access?.allowed, true)
    }

    func testAlreadyOwnedCheckoutRefreshesSyncedReceiptWithoutRepeatingSyncEvent() async throws {
        let api = RestoreRefreshAPI()
        let harness = makeRestoreRefreshHarness(api: api)
        harness.adapter.configureAlreadyOwned()
        let native = MockStoreProduct(id: "store-product-1", displayName: "Subscription",
            description: "Subscription", price: 9.99, displayPrice: "$9.99")
        var product = StoreProduct(productId: "product-1", storeProductId: native.id,
            placementId: "placement-1", name: native.displayName, description: native.description,
            price: native.displayPrice, period: nil, productType: native.productType, appStoreProduct: native)
        product.purchaseContext = commercialContext()
        _ = try await harness.service.purchase(product)
        XCTAssertEqual(api.requests, [.init(jwt: "current-jws-1", distinctId: "restore-owner", reason: .purchase)])
        let feature = await harness.features.getCached(featureId: "pro", entityId: nil)
        XCTAssertEqual(feature?.allowed, true)
        XCTAssertEqual(harness.adapter.purchasedProducts.count, 1)
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.purchaseSynced }.count, 0)
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0)
    }

    func testProfileReadyDoesNotRefreshAlreadySyncedReceipt() async {
        let api = RestoreRefreshAPI()
        let harness = makeRestoreRefreshHarness(api: api)
        await harness.observer.retryAfterProfileReady()
        XCTAssertEqual(api.requests, [])
        // The second scan also covers the in-memory marker after retained evidence drains.
        await harness.observer.retryAfterProfileReady()
        XCTAssertEqual(api.requests, [])
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.purchaseSynced }.count, 0)
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0)
        XCTAssertEqual(harness.sink.routedCaptureCount, 0)
    }

    func testRestoreStartsEveryRefreshBeforeWaitingForBackendResponses() async throws {
        let entered = expectation(description: "both receipt refreshes started")
        entered.expectedFulfillmentCount = 2
        let api = HeldRestoreRefreshAPI(onCall: { entered.fulfill() })
        let harness = makeRestoreRefreshHarness(api: api, count: 2)
        let restore = Task { try await harness.service.restore() }
        await fulfillment(of: [entered], timeout: 2)
        let callsBeforeRelease = await api.requests
        XCTAssertEqual(Set(callsBeforeRelease), Set(["current-jws-1:restore-owner", "current-jws-2:restore-owner"]))
        // Release even on failure so the original serial implementation cannot strand this test.
        await api.release()
        _ = try await restore.value
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.restoreCompleted }.count, 1)
        XCTAssertEqual(harness.sink.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count, 0)
    }

    private func makeRestoreRefreshHarness(api: any PurchaseSynchronizing, count: Int = 1)
        -> (service: TransactionService, observer: TransactionObserver, adapter: MockNativeStoreKitPurchaseAdapter,
            sink: RecoveryEventSink, features: FeatureService, identity: MockIdentityService) {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("restore-owner")
        let scope = PurchaseStorageScope.testFixture
        let settings = NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "restore-test"))
        let features = FeatureService(api: mocks.nuxieApi, identity: identity, profile: mocks.profileService,
            dateProvider: mocks.dateProvider, featureInfo: FeatureInfo(), cacheTTL: 300)
        var context = commercialContext()
        context.journeyId = "completed-journey"
        let rows = (1...count).map { index in StoredTransactionEvidence(scope: scope, transactionJws: "",
            transactionId: "retained-\(index)", originalTransactionId: "original-\(index)",
            productId: "store-product-\(index)", distinctId: "restore-owner", recordedAt: mocks.dateProvider.now(),
            isRevoked: false, commercialContext: context, completionDeliveredAt: mocks.dateProvider.now(),
            answeredAt: mocks.dateProvider.now().addingTimeInterval(-600)) }
        let store = ControlledTransactionEvidenceStore(entries: Dictionary(uniqueKeysWithValues: rows.map { ($0.transactionId, $0) }), saveSucceeds: true)
        let sink = RecoveryEventSink()
        let adapter = MockNativeStoreKitPurchaseAdapter()
        adapter.restoreResult = .restored
        let box = LateBound<TransactionService>()
        let observer = TransactionObserver(api: api, features: features, identity: identity, settings: settings,
            eventSink: sink, transactionServiceProvider: { box.get() }, evidenceStore: store,
            purchaseStorageScope: scope, dateProvider: mocks.dateProvider, unfinishedRecoveryTransactions: { [] },
            currentEntitlementRecoveryTransactions: {
                (1...count).map { index in StoreTransactionRecoveryItem(update: VerifiedStoreTransactionUpdate(
                    transactionId: "retained-\(index)", originalTransactionId: "original-\(index)",
                    productId: "store-product-\(index)", appAccountToken: scope.appAccountToken(distinctId: "restore-owner"),
                    isRevoked: false, isUpgraded: false, finish: {}), jwsRepresentation: "current-jws-\(index)") }
            })
        let service = TransactionService(productService: mocks.productService, transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(), dateProvider: mocks.dateProvider,
            settings: settings, eventSink: sink, purchaseStorageScope: scope, identityService: identity,
            nativePurchaseAdapter: adapter, featureService: features)
        box.set(service)
        addTeardownBlock { await observer.stopListening() }
        return (service, observer, adapter, sink, features, identity)
    }

    func testPurchaseCompletionEventIdentityIsScopedAcrossAppEnvironmentAndStore() async {
        let mocks = MockFactory.shared
        let configuration = NuxieConfiguration(apiKey: "scope-test")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        func makeObserver(scope: PurchaseStorageScope) -> TransactionObserver {
            TransactionObserver(
                api: RecoverySyncAPI(succeeds: true),
                features: features,
                identity: mocks.identityService,
                settings: settings,
                eventSink: RecoveryEventSink(),
                transactionServiceProvider: { fatalError("unused") },
                evidenceStore: InMemoryTransactionEvidenceStore(),
                purchaseStorageScope: scope,
                dateProvider: mocks.dateProvider,
                activeStoreOriginalTransactionIDs: { [] }
            )
        }

        let scopes = [
            PurchaseStorageScope(
                appIdentifierHash: "app-a",
                environment: "production",
                storeEnvironment: .appStore
            ),
            PurchaseStorageScope(
                appIdentifierHash: "app-b",
                environment: "production",
                storeEnvironment: .appStore
            ),
            PurchaseStorageScope(
                appIdentifierHash: "app-a",
                environment: "staging",
                storeEnvironment: .appStore
            ),
            PurchaseStorageScope(
                appIdentifierHash: "app-a",
                environment: "production",
                storeEnvironment: .testStore
            ),
        ]
        var eventIds: [String] = []
        for scope in scopes {
            eventIds.append(await makeObserver(scope: scope)
                .purchaseCompletionEventId(transactionId: "transaction-1"))
        }

        XCTAssertEqual(Set(eventIds).count, scopes.count)
        XCTAssertEqual(
            eventIds[0],
            "purchase-completed:app-a:production:appStore:transaction-1"
        )
        XCTAssertEqual(
            eventIds[3],
            "purchase-completed:app-a:production:testStore:transaction-1"
        )
    }

    func testCanonicalCompletionPayloadChangesOnlyInSourceProvenance() throws {
        var context = commercialContext()
        context.journeyId = "checkout-journey"
        let recoveredContext = try JSONDecoder().decode(
            PurchaseCommercialContext.self,
            from: JSONEncoder().encode(context)
        )
        let directCallback = purchaseCompletionProperties(
            context: context,
            transactionId: "transaction-1",
            testStore: false,
            storeEnvironment: nil,
            source: .checkout
        )
        let storeUpdateRecovery = purchaseCompletionProperties(
            context: recoveredContext,
            transactionId: "transaction-1",
            testStore: false,
            storeEnvironment: nil,
            source: .transactionStream
        )

        XCTAssertEqual(
            directCallback["source"] as? String,
            PurchaseOutcomeSource.checkout.rawValue
        )
        XCTAssertEqual(
            storeUpdateRecovery["source"] as? String,
            PurchaseOutcomeSource.transactionStream.rawValue
        )

        var directPayload = directCallback
        var recoveryPayload = storeUpdateRecovery
        directPayload.removeValue(forKey: "source")
        recoveryPayload.removeValue(forKey: "source")

        XCTAssertEqual(
            directPayload as NSDictionary,
            recoveryPayload as NSDictionary
        )
        XCTAssertEqual(
            directPayload as NSDictionary,
            [
                "product_id": "product-1",
                "placement_id": "placement-1",
                "store_product_id": "store-product-1",
                "experience_id": "experience-1",
                "experience_version_id": "version-1",
                "journey_id": "checkout-journey",
                "test_store": false,
                "transaction_id": "transaction-1",
                "display_price": "$9.99",
                "price": 9.99,
            ] as NSDictionary
        )
    }

    /// A purchase a Nux Experience version offered.
    private func nuxContext() -> PurchaseCommercialContext {
        PurchaseCommercialContext(
            offer: .nux(NuxPurchaseOffer(
                experienceId: "exp_paywall",
                experienceVersionId: "ver_paywall_3",
                appPlatformId: "app_ios",
                environment: "test"
            )),
            storeProductId: "com.example.pro.yearly",
            displayPrice: "$59.99",
            price: 59.99
        )
    }

    /// A Nux Experience's purchase names its Experience, its version and the
    /// App Store product, and neither a catalog Product nor a Placement.
    func testANuxCompletionNamesItsVersionAndNeitherACatalogProductNorAPlacement() {
        let properties = purchaseCompletionProperties(
            context: nuxContext(),
            transactionId: "transaction-1",
            testStore: false,
            storeEnvironment: nil,
            source: .checkout
        )

        XCTAssertEqual(
            properties as NSDictionary,
            [
                "store_product_id": "com.example.pro.yearly",
                "experience_id": "exp_paywall",
                "experience_version_id": "ver_paywall_3",
                "source": PurchaseOutcomeSource.checkout.rawValue,
                "test_store": false,
                "transaction_id": "transaction-1",
                "display_price": "$59.99",
                "price": 59.99,
            ] as NSDictionary
        )
    }

    /// The purchase synced report of a Nux Experience's purchase names its
    /// Experience and version, and no Placement or Journey.
    func testANuxPurchaseSyncedReportNamesItsVersionAndNoPlacement() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let evidence = StoredTransactionEvidence(
            transactionJws: "signed-jws",
            transactionId: "nux-sync",
            originalTransactionId: "original-1",
            productId: "com.example.pro.yearly",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            commercialContext: nuxContext()
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let events = RecoveryEventSink()
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: NuxieInternalConfiguration().featureCacheTTL
            ),
            identity: mocks.identityService,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "app-a")),
            eventSink: events,
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: evidenceStore,
            purchaseStorageScope: .testFixture,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let synced = await observer.syncTransaction(
            transactionJws: evidence.transactionJws,
            transactionId: evidence.transactionId,
            productId: evidence.productId,
            originalTransactionId: evidence.originalTransactionId
        )

        XCTAssertTrue(synced)
        let reports = events.events.filter { $0.name == SystemEventNames.purchaseSynced }
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(
            reports.first?.properties as NSDictionary?,
            [
                "transaction_id": "nux-sync",
                "original_transaction_id": "original-1",
                "product_id": "com.example.pro.yearly",
                "customer_id": "customer-a",
                "experience_id": "exp_paywall",
                "experience_version_id": "ver_paywall_3",
            ] as NSDictionary
        )
    }

    /// A checkout record of a Nux Experience's purchase is stored in this
    /// form and read back as it was written.
    func testANuxCheckoutRecordRoundTripsThroughItsStoredForm() throws {
        let stored = Data("""
            {"offer": {"nux": {"_0": {"experienceId": "exp_paywall", "experienceVersionId": "ver_paywall_3",
              "appPlatformId": "app_ios", "environment": "test"}}},
             "storeProductId": "com.example.pro.yearly", "displayPrice": "$59.99", "price": 59.99}
            """.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode(PurchaseCommercialContext.self, from: stored),
            nuxContext()
        )

        let scope = PurchaseStorageScope.testFixture
        let record = PendingPurchaseRecord(
            scope: scope,
            distinctId: "buyer",
            appAccountToken: scope.appAccountToken(distinctId: "buyer"),
            commercialContext: nuxContext(),
            recordedAt: Date(timeIntervalSince1970: 1_800_000_000),
            localEntitlementGrants: [],
            state: .checkout,
            checkoutCompletionEventId: "checkout-completion"
        )
        let read = try JSONDecoder().decode(
            PendingPurchaseRecord.self,
            from: JSONEncoder().encode(record)
        )
        XCTAssertEqual(read.commercialContext, nuxContext())
        XCTAssertEqual(read.distinctId, "buyer")
        XCTAssertEqual(read.checkoutCompletionEventId, "checkout-completion")
    }

    func testAccountTokenIsStableOnlyInsideExactRuntimeScope() {
        let live = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let test = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "development",
            storeEnvironment: .testStore
        )

        XCTAssertEqual(
            live.appAccountToken(distinctId: "customer-a"),
            live.appAccountToken(distinctId: "customer-a")
        )
        XCTAssertNotEqual(
            live.appAccountToken(distinctId: "customer-a"),
            live.appAccountToken(distinctId: "customer-b")
        )
        XCTAssertNotEqual(
            live.appAccountToken(distinctId: "customer-a"),
            test.appAccountToken(distinctId: "customer-a")
        )
    }

    func testAppScopeSurvivesPublishableKeyRotation() {
        for (oldKey, newKey) in [
            ("pk_test_old", "pk_test_new"),
            ("pk_live_old", "pk_live_new"),
        ] {
            let first = PurchaseStorageScope(
                appIdentifier: "com.example.host-app",
                apiKey: oldKey,
                testStoreEnabled: false
            )
            let rotated = PurchaseStorageScope(
                appIdentifier: "com.example.host-app",
                apiKey: newKey,
                testStoreEnabled: false
            )

            XCTAssertEqual(first, rotated)
            XCTAssertEqual(
                first.appAccountToken(distinctId: "customer"),
                rotated.appAccountToken(distinctId: "customer")
            )
        }
    }

    /// The service environment selects which Nuxie service the SDK talks to.
    /// It must not change which customer a StoreKit purchase belongs to: the
    /// server derives the token from the key's mode alone (UNIV-5182).
    func testAccountTokenFollowsKeyModeNotServiceEnvironment() {
        let production = NuxieConfiguration(apiKey: "pk_test_debug_build")
        let development = NuxieConfiguration(apiKey: "pk_test_debug_build")
        development.environment = .development
        let scopes = [production, development].map {
            PurchaseStorageScope(
                appIdentifier: "com.example.host-app",
                apiKey: $0.apiKey,
                testStoreEnabled: $0.testStoreEnabled
            )
        }

        XCTAssertEqual(scopes[0], scopes[1])
        XCTAssertEqual(scopes[0].environment, "development")
        XCTAssertEqual(
            PurchaseStorageScope(
                appIdentifier: "com.example.host-app",
                apiKey: "pk_live_release_build",
                testStoreEnabled: false
            ).environment,
            "production"
        )
    }

    /// The phone no longer works out an owner from the account token: once
    /// the checkout binding retires, recovery leaves the renewal to the
    /// ordinary StoreKit update path, which sends it for the current customer.
    /// StoreKit delivers `evidence` (its unfinished transactions at launch,
    /// as the production recovery scan does), and the send it starts is
    /// awaited.
    @discardableResult
    private func redeliver(
        _ evidence: StoreTransactionEvidence,
        appAccountToken: UUID?,
        to observer: TransactionObserver
    ) async -> PurchaseCommitResult {
        let result = await observer.handleVerifiedTransaction(
            VerifiedStoreTransactionUpdate(
                transactionId: evidence.transactionId,
                originalTransactionId: evidence.originalTransactionId,
                productId: evidence.productId,
                appAccountToken: appAccountToken,
                isRevoked: false,
                isUpgraded: false,
                finish: evidence.finish
            ),
            jwsRepresentation: evidence.transactionJws,
            source: .startupRecovery
        )
        _ = await result.syncTask?.value
        return result
    }

    func testRenewalWithoutACheckoutBindingIsNotClaimedForItsTokenOwner() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-b")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("purchase-owner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let ownershipStore = PurchaseAccountOwnershipStore(
            customStoragePath: root,
            scope: scope
        )
        XCTAssertTrue(ownershipStore.upsert(StoredPurchaseAccountOwnership(
            scope: scope,
            appAccountToken: token,
            distinctId: "customer-a",
            productAuthorities: ["store-product-1": .nativeStoreKit]
        )))
        let relaunchedOwnershipStore = PurchaseAccountOwnershipStore(
            customStoragePath: root,
            scope: scope
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: relaunchedOwnershipStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let api = RecoverySyncAPI(succeeds: true)
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let renewal = StoreTransactionEvidence(
            transactionJws: "renewal-jws",
            transactionId: "renewal-transaction",
            originalTransactionId: "original-transaction",
            productId: "store-product-1",
            finish: { await finishes.increment() }
        )

        // StoreKit delivers the renewal at launch. No checkout binding names
        // its token owner, so it is sent for the current customer.
        let result = await redeliver(renewal, appAccountToken: token, to: observer)

        XCTAssertTrue(result.committed)
        XCTAssertEqual(api.recordedCustomers, ["customer-b"], "never for its token owner")
    }

    func testProviderOwnershipOverridesPersistedNuxieTokenForRenewal() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let ownershipStore = InMemoryPurchaseAccountOwnershipStore()
        XCTAssertTrue(ownershipStore.upsert(StoredPurchaseAccountOwnership(
            scope: scope,
            appAccountToken: token,
            distinctId: "customer-a",
            productAuthorities: ["store-product-1": .providerConnector]
        )))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        settings.setPurchaseDelegate(MockPurchaseDelegate())
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: ownershipStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let api = RecoverySyncAPI(succeeds: true)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let renewal = StoreTransactionEvidence(
            transactionJws: "provider-renewal-jws",
            transactionId: "provider-renewal",
            originalTransactionId: "provider-original",
            productId: "store-product-1",
            finish: { await finishes.increment() }
        )

        let result = await redeliver(renewal, appAccountToken: token, to: observer)

        XCTAssertFalse(result.committed)
        XCTAssertTrue(api.recordedCustomers.isEmpty)
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 0)
    }

    func testExternalBillingIgnoresVerifiedUpdatesForEveryAccountTokenMatch() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer-b")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let customerAToken = scope.appAccountToken(distinctId: "customer-a")
        let customerBToken = scope.appAccountToken(distinctId: "customer-b")
        let pendingStore = InMemoryPendingPurchaseStore()
        let pending = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-b",
            appAccountToken: customerBToken,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .pending,
            evidenceAuthority: .nativeStoreKit
        )
        XCTAssertTrue(pendingStore.save([
            "customer-b::store-product-1": pending,
        ]))
        let ownershipStore = InMemoryPurchaseAccountOwnershipStore()
        XCTAssertTrue(ownershipStore.upsert(StoredPurchaseAccountOwnership(
            scope: scope,
            appAccountToken: customerAToken,
            distinctId: "customer-a",
            productAuthorities: ["store-product-1": .nativeStoreKit]
        )))
        XCTAssertTrue(ownershipStore.upsert(StoredPurchaseAccountOwnership(
            scope: scope,
            appAccountToken: customerBToken,
            distinctId: "customer-b",
            productAuthorities: ["store-product-1": .nativeStoreKit]
        )))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        settings.setPurchaseDelegate(MockPurchaseDelegate())
        let events = RecoveryEventSink()
        let features = RecoveryFeatureRecorder()
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: pendingStore,
            accountOwnershipStore: ownershipStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: events,
            purchaseStorageScope: scope,
            identityService: identity,
            featureService: features,
            activeProductEvidenceAuthority: { _ in .providerConnector }
        )
        let api = RecoverySyncAPI(succeeds: true)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: identity,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let accountTokens: [UUID?] = [
            nil,
            UUID(),
            customerAToken,
            customerBToken,
        ]

        for (index, appAccountToken) in accountTokens.enumerated() {
            await observer.handleVerifiedTransaction(
                VerifiedStoreTransactionUpdate(
                    transactionId: "external-owned-update-\(index)",
                    originalTransactionId: "external-owned-original-\(index)",
                    productId: "store-product-1",
                    appAccountToken: appAccountToken,
                    isRevoked: false,
                    isUpgraded: false,
                    finish: { await finishes.increment() }
                ),
                jwsRepresentation: "external-owned-jws-\(index)",
                source: .transactionStream
            )
        }

        XCTAssertTrue(api.recordedCustomers.isEmpty)
        XCTAssertTrue(events.events.isEmpty)
        XCTAssertTrue(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty
        )
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 0)
        let retainedPending = await service.checkoutBinding(
            named: pending.checkoutCompletionEventId
        )
        XCTAssertEqual(retainedPending, pending)
    }

    func testNoCacheOfflineStartupRecoversOnceAfterProductAuthorityAdmission() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let dateProvider = MockDateProvider()
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        settings.setPurchaseDelegate(MockPurchaseDelegate())

        let providerAuthority = SuspendedProductAuthority()
        let providerSource = RecoveryTransactionSourceProbe()
        let providerFinishes = FinishCounter()
        await providerSource.setUnfinished([StoreTransactionRecoveryItem(
            update: VerifiedStoreTransactionUpdate(
                transactionId: "provider-cold-unfinished",
                originalTransactionId: "provider-cold-original",
                productId: "store-product-1",
                appAccountToken: nil,
                isRevoked: false,
                isUpgraded: false,
                finish: { await providerFinishes.increment() }
            ),
            jwsRepresentation: "provider-cold-jws"
        )])
        let providerAPI = RecoverySyncAPI(succeeds: true)
        let providerFeatures = RecoveryFeatureRecorder()
        let providerService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: InMemoryPurchaseAccountOwnershipStore(),
            dateProvider: dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: identity,
            featureService: providerFeatures,
            activeProductEvidenceAuthority: { productId in
                await providerAuthority.resolve(productId)
            }
        )
        let providerObserver = TransactionObserver(
            api: providerAPI,
            features: providerFeatures,
            identity: identity,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { providerService },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: dateProvider,
            activeStoreOriginalTransactionIDs: { [] },
            unfinishedRecoveryTransactions: {
                await providerSource.unfinishedItems()
            },
            currentEntitlementRecoveryTransactions: {
                await providerSource.currentEntitlementItems()
            }
        )

        await providerObserver.retryStoredEvidence()
        XCTAssertTrue(providerAPI.recordedCustomers.isEmpty)
        let providerFinishBeforeReady = await providerFinishes.count()
        XCTAssertEqual(providerFinishBeforeReady, 0)

        let providerFeatureSyncs = AsyncCallCounter()
        await NuxieSDK.runProfilePrefetch(
            refetch: {
                throw NuxieNetworkError.invalidResponse
            },
            recoverProfileDependentState: {},
            syncFeatures: { await providerFeatureSyncs.increment() }
        )
        let providerReadsWhileOffline = await providerSource.readCounts()
        XCTAssertEqual(providerReadsWhileOffline.unfinished, 1)
        XCTAssertEqual(providerReadsWhileOffline.currentEntitlements, 0)
        let providerAdmission = JourneyReleaseCatalog(
            productService: mocks.productService,
            releaseStore: JourneyReleaseAcquisitionStore()
        )
        await providerAdmission.setProductAuthorityChangeHandler {
            await providerObserver.retryAfterProfileReady()
        }
        await providerAuthority.set(.providerConnector)
        let emptyProfile = JourneyProfileCatalog.Snapshot(
            profile: TestJourneyProfile.response().planeProfile,
            releasesByDigest: [:]
        )
        if let prepared = try? await providerAdmission.prepareJourneyProfile(
            emptyProfile
        ) {
            _ = await providerAdmission.commitJourneyProfile(
                prepared,
                generation: 1
            )
        }
        XCTAssertTrue(providerAPI.recordedCustomers.isEmpty)
        let providerFinishAfterReady = await providerFinishes.count()
        XCTAssertEqual(providerFinishAfterReady, 0)
        let providerReads = await providerSource.readCounts()
        XCTAssertEqual(providerReads.unfinished, 2)
        XCTAssertEqual(providerReads.currentEntitlements, 1)
        let providerFeatureSyncCount = await providerFeatureSyncs.count()
        XCTAssertEqual(providerFeatureSyncCount, 0)
        if let prepared = try? await providerAdmission.prepareJourneyProfile(
            emptyProfile
        ) {
            _ = await providerAdmission.commitJourneyProfile(
                prepared,
                generation: 2
            )
        }
        let providerReadsAfterRepeatedAdmission = await providerSource.readCounts()
        XCTAssertEqual(providerReadsAfterRepeatedAdmission.unfinished, 2)
        XCTAssertEqual(providerReadsAfterRepeatedAdmission.currentEntitlements, 1)

        let nativeAuthority = SuspendedProductAuthority()
        let nativeSource = RecoveryTransactionSourceProbe()
        let nativeFinishes = FinishCounter()
        let nativeRecoveryItem = StoreTransactionRecoveryItem(
            update: VerifiedStoreTransactionUpdate(
                transactionId: "native-cold-entitlement",
                originalTransactionId: "native-cold-original",
                productId: "store-product-1",
                appAccountToken: scope.appAccountToken(distinctId: "customer-a"),
                isRevoked: false,
                isUpgraded: false,
                finish: { await nativeFinishes.increment() }
            ),
            jwsRepresentation: "native-cold-jws"
        )
        // StoreKit may expose the same active subscription through both the
        // unfinished queue and current entitlements during one ready pass.
        await nativeSource.setUnfinished([nativeRecoveryItem])
        await nativeSource.setCurrentEntitlements([nativeRecoveryItem])
        let nativeAPI = RecoverySyncAPI(succeeds: true)
        let nativeFeatures = RecoveryFeatureRecorder()
        let nativeSettings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let nativeService = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: InMemoryPurchaseAccountOwnershipStore(),
            dateProvider: dateProvider,
            settings: nativeSettings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: identity,
            featureService: nativeFeatures,
            activeProductEvidenceAuthority: { productId in
                await nativeAuthority.resolve(productId)
            }
        )
        let nativeObserver = TransactionObserver(
            api: nativeAPI,
            features: nativeFeatures,
            identity: identity,
            settings: nativeSettings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { nativeService },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: dateProvider,
            activeStoreOriginalTransactionIDs: { [] },
            unfinishedRecoveryTransactions: {
                await nativeSource.unfinishedItems()
            },
            currentEntitlementRecoveryTransactions: {
                await nativeSource.currentEntitlementItems()
            }
        )

        await nativeObserver.retryStoredEvidence()
        XCTAssertTrue(nativeAPI.recordedCustomers.isEmpty)
        let nativeFinishBeforeReady = await nativeFinishes.count()
        XCTAssertEqual(nativeFinishBeforeReady, 0)

        let nativeFeatureSyncs = AsyncCallCounter()
        await NuxieSDK.runProfilePrefetch(
            refetch: {
                throw NuxieNetworkError.invalidResponse
            },
            recoverProfileDependentState: {},
            syncFeatures: { await nativeFeatureSyncs.increment() }
        )
        let nativeReadsWhileOffline = await nativeSource.readCounts()
        XCTAssertEqual(nativeReadsWhileOffline.unfinished, 1)
        XCTAssertEqual(nativeReadsWhileOffline.currentEntitlements, 0)
        let nativeAdmission = JourneyReleaseCatalog(
            productService: mocks.productService,
            releaseStore: JourneyReleaseAcquisitionStore()
        )
        await nativeAdmission.setProductAuthorityChangeHandler {
            await nativeObserver.retryAfterProfileReady()
        }
        await nativeAuthority.set(.readyNoMatch)
        if let prepared = try? await nativeAdmission.prepareJourneyProfile(
            emptyProfile
        ) {
            _ = await nativeAdmission.commitJourneyProfile(
                prepared,
                generation: 1
            )
        }
        XCTAssertEqual(nativeAPI.recordedCustomers, ["customer-a"])
        let nativeFinishAfterReady = await nativeFinishes.count()
        XCTAssertEqual(nativeFinishAfterReady, 1)
        let nativeReads = await nativeSource.readCounts()
        XCTAssertEqual(nativeReads.unfinished, 2)
        XCTAssertEqual(nativeReads.currentEntitlements, 1)
        let nativeFeatureSyncCount = await nativeFeatureSyncs.count()
        XCTAssertEqual(nativeFeatureSyncCount, 0)
        if let prepared = try? await nativeAdmission.prepareJourneyProfile(
            emptyProfile
        ) {
            _ = await nativeAdmission.commitJourneyProfile(
                prepared,
                generation: 2
            )
        }
        let nativeReadsAfterRepeatedAdmission = await nativeSource.readCounts()
        XCTAssertEqual(nativeReadsAfterRepeatedAdmission.unfinished, 2)
        XCTAssertEqual(nativeReadsAfterRepeatedAdmission.currentEntitlements, 1)
    }

    func testProviderStartupEvidenceRemainsConnectorOwnedWithoutCheckoutHistory() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let dateProvider = MockDateProvider()
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        settings.setPurchaseDelegate(MockPurchaseDelegate())
        let eventSink = RecoveryEventSink()
        let features = RecoveryFeatureRecorder()
        let pendingStore = InMemoryPendingPurchaseStore()
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: pendingStore,
            accountOwnershipStore: InMemoryPurchaseAccountOwnershipStore(),
            dateProvider: dateProvider,
            settings: settings,
            eventSink: eventSink,
            purchaseStorageScope: scope,
            identityService: identity,
            featureService: features,
            activeProductEvidenceAuthority: { productId in
                productId == "store-product-1" ? .providerConnector : .readyNoMatch
            }
        )
        let api = RecoverySyncAPI(succeeds: true)
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: identity,
            settings: settings,
            eventSink: eventSink,
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        await observer.handleVerifiedTransaction(
            VerifiedStoreTransactionUpdate(
                transactionId: "provider-restored-transaction",
                originalTransactionId: "provider-restored-original",
                productId: "store-product-1",
                appAccountToken: nil,
                isRevoked: false,
                isUpgraded: false,
                finish: { await finishes.increment() }
            ),
            jwsRepresentation: "provider-restored-jws",
            source: .startupRecovery,
            requester: .named("customer-a"),
            resolvesPendingPurchase: false,
            allowsDurableCheckoutAuthority: false
        )

        XCTAssertTrue(api.recordedCustomers.isEmpty)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 0)
        XCTAssertTrue(eventSink.events.isEmpty)
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)

        let token = scope.appAccountToken(distinctId: "customer-a")
        XCTAssertTrue(pendingStore.save(["customer-a::store-product-1":
            PendingPurchaseRecord(
                scope: scope,
                distinctId: "customer-a",
                appAccountToken: token,
                commercialContext: commercialContext(),
                recordedAt: dateProvider.now(),
                localEntitlementGrants: [],
                state: .checkout,
                evidenceAuthority: .nativeStoreKit
            )
        ]))
        await observer.handleVerifiedTransaction(
            VerifiedStoreTransactionUpdate(
                transactionId: "provider-restored-with-stale-native-checkout",
                originalTransactionId: "provider-restored-stale-original",
                productId: "store-product-1",
                appAccountToken: token,
                isRevoked: false,
                isUpgraded: false,
                finish: { await finishes.increment() }
            ),
            jwsRepresentation: "provider-restored-stale-jws",
            source: .startupRecovery,
            requester: .named("customer-a"),
            resolvesPendingPurchase: false,
            allowsDurableCheckoutAuthority: false
        )
        XCTAssertTrue(api.recordedCustomers.isEmpty)
        let retainedFinishCount = await finishes.count()
        XCTAssertEqual(retainedFinishCount, 0)
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
    }

    /// Without a checkout binding, recovery claims neither a Nuxie-token nor a
    /// host-token transaction; both are left to the StoreKit update path.
    /// StoreKit's deliveries after a reinstall, with no checkout binding,
    /// complete no checkout: each is sent for the current customer as a
    /// sync, and no checkout completion is reported.
    func testReinstallRecoveryCompletesNoCheckoutWithoutABinding() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: InMemoryPurchaseAccountOwnershipStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let api = RecoverySyncAPI(succeeds: true)
        let events = RecoveryEventSink()
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { service },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let nuxieFinishes = FinishCounter()
        let hostFinishes = FinishCounter()
        let nuxieEvidence = StoreTransactionEvidence(
            transactionJws: "reinstall-jws",
            transactionId: "reinstall-transaction",
            originalTransactionId: "reinstall-original",
            productId: "store-product-1",
            finish: { await nuxieFinishes.increment() }
        )
        let hostEvidence = StoreTransactionEvidence(
            transactionJws: "host-jws",
            transactionId: "host-transaction",
            originalTransactionId: "host-original",
            productId: "host-product",
            finish: { await hostFinishes.increment() }
        )

        await redeliver(
            nuxieEvidence,
            appAccountToken: scope.appAccountToken(distinctId: "customer-a"),
            to: observer
        )
        await redeliver(hostEvidence, appAccountToken: UUID(), to: observer)

        XCTAssertEqual(api.recordedCustomers, ["customer-a", "customer-a"])
        XCTAssertTrue(
            events.events.filter { $0.name == SystemEventNames.purchaseCompleted }.isEmpty,
            "no checkout completes without its binding"
        )
        let nuxieFinishCount = await nuxieFinishes.count()
        let hostFinishCount = await hostFinishes.count()
        XCTAssertEqual(nuxieFinishCount, 1)
        XCTAssertEqual(hostFinishCount, 1)
    }

    func testFailedDurableMarkerConsumptionReturnsFalse() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let record = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer",
            appAccountToken: scope.appAccountToken(distinctId: "customer"),
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .pending
        )
        let store = FailingPendingPurchaseStore(
            entries: ["customer::store-product-1": record]
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: store,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )

        let consumed = await service.retireCheckoutBinding(
            named: record.checkoutCompletionEventId
        )

        XCTAssertFalse(consumed)
        XCTAssertEqual(store.load().valueTreatingAbsentAsEmpty([:])!["customer::store-product-1"], record)
    }

    func testDurablePurchaseArtifactsCannotCrossRuntimeScopes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("purchase-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let live = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let test = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "development",
            storeEnvironment: .testStore
        )
        let liveStore = TransactionEvidenceStore(
            customStoragePath: root,
            scope: live
        )
        let testStore = TransactionEvidenceStore(
            customStoragePath: root,
            scope: test
        )
        let evidence = StoredTransactionEvidence(
            scope: live,
            transactionJws: "live-jws",
            transactionId: "transaction",
            originalTransactionId: "original",
            productId: "product",
            distinctId: "customer",
            recordedAt: Date(timeIntervalSince1970: 10),
            isRevoked: false
        )

        XCTAssertTrue(liveStore.save([evidence.transactionId: evidence]))
        XCTAssertEqual(liveStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId], evidence)
        XCTAssertTrue(testStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)

        let liveRecovery = PendingPurchaseStore(
            customStoragePath: root,
            scope: live
        )
        let testRecovery = PendingPurchaseStore(
            customStoragePath: root,
            scope: test
        )
        let recovery = PendingPurchaseRecord(
            scope: live,
            distinctId: "customer",
            appAccountToken: live.appAccountToken(distinctId: "customer"),
            commercialContext: commercialContext(),
            recordedAt: Date(timeIntervalSince1970: 10),
            localEntitlementGrants: [],
            state: .checkout
        )
        XCTAssertTrue(liveRecovery.save(["recovery": recovery]))
        XCTAssertNotNil(liveRecovery.load().valueTreatingAbsentAsEmpty([:])!["recovery"])
        XCTAssertTrue(testRecovery.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)

        let liveOwnership = PurchaseAccountOwnershipStore(
            customStoragePath: root,
            scope: live
        )
        let testOwnership = PurchaseAccountOwnershipStore(
            customStoragePath: root,
            scope: test
        )
        let token = live.appAccountToken(distinctId: "customer")
        XCTAssertTrue(liveOwnership.upsert(StoredPurchaseAccountOwnership(
            scope: live,
            appAccountToken: token,
            distinctId: "customer",
            productAuthorities: ["product": .nativeStoreKit]
        )))
        XCTAssertEqual(
            liveOwnership.evidenceAuthority(for: token, productId: "product", scope: live),
            .nativeStoreKit
        )
        XCTAssertNil(testOwnership.evidenceAuthority(for: token, productId: "product", scope: test))
    }

    func testRelaunchRecoversExactCheckoutOnceForOriginalCustomer() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-b")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("purchase-relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let recoveryStore = PendingPurchaseStore(
            customStoragePath: root,
            scope: scope
        )
        let recovery = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-a",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [
                StoredLocalEntitlementGrant(
                    featureId: "premium",
                    featureExternalId: nil,
                    allowanceType: "boolean",
                    allowance: nil
                )
            ],
            state: .checkout,
            evidenceAuthority: .nativeStoreKit
        )
        XCTAssertTrue(recoveryStore.save(["customer-a::store-product-1": recovery]))

        let evidenceStore = InMemoryTransactionEvidenceStore()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300,
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: recoveryStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService,
            featureService: features
        )
        let api = RecoverySyncAPI(succeeds: false)
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { ["original-1"] }
        )
        let finishes = FinishCounter()
        let evidence = StoreTransactionEvidence(
            transactionJws: "signed-jws",
            transactionId: "transaction-1",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            finish: { await finishes.increment() }
        )

        // StoreKit delivers the checkout's transaction twice at launch.
        let first = await redeliver(evidence, appAccountToken: token, to: observer)
        let duplicate = await redeliver(evidence, appAccountToken: token, to: observer)

        XCTAssertTrue(first.committed)
        XCTAssertTrue(duplicate.committed)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 1)
        XCTAssertFalse(api.recordedCustomers.isEmpty)
        XCTAssertEqual(Set(api.recordedCustomers), ["customer-a"], "always for the checkout's customer")
        XCTAssertTrue(
            recoveryStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty
        )
        XCTAssertEqual(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?.commercialContext,
            commercialContext()
        )
        let activeCustomerAccess = await features.getCached(
            featureId: "premium",
            entityId: nil
        )
        XCTAssertNotEqual(activeCustomerAccess?.allowed, true)
    }

    func testRelaunchDoesNotFinishWhenRecoveryDeletionFails() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let recoveryStore = RecoveryDeletionFailureStore()
        let recovery = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-a",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .checkout
        )
        XCTAssertTrue(recoveryStore.save([
            "customer-a::store-product-1": recovery,
        ]))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: recoveryStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let evidence = StoreTransactionEvidence(
            transactionJws: "signed-jws",
            transactionId: "transaction-delete-failure",
            originalTransactionId: "original-delete-failure",
            productId: "store-product-1",
            finish: { await finishes.increment() }
        )

        let result = await redeliver(evidence, appAccountToken: token, to: observer)

        XCTAssertTrue(result.committed)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 0)
        XCTAssertEqual(
            recoveryStore.load().valueTreatingAbsentAsEmpty([:])!["customer-a::store-product-1"],
            recovery
        )
    }

    func testStoredEvidenceRecoveryRetiresCheckoutBeforeFinishing() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let store = InMemoryPendingPurchaseStore()
        let recovery = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-a",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .checkout
        )
        XCTAssertTrue(store.save(["customer-a::store-product-1": recovery]))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: store,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let retiredFirst = FinishCounter()
        let evidence = StoreTransactionEvidence(
            transactionJws: "retire-first-jws",
            transactionId: "retire-first",
            originalTransactionId: "retire-first-original",
            productId: "store-product-1",
            finish: {
                await finishes.increment()
                if store.load().valueTreatingAbsentAsEmpty([:])?.isEmpty == true {
                    await retiredFirst.increment()
                }
            }
        )

        let result = await redeliver(evidence, appAccountToken: token, to: observer)

        XCTAssertTrue(result.committed)
        XCTAssertTrue(store.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 1)
        let retiredBeforeFinish = await retiredFirst.count()
        XCTAssertEqual(retiredBeforeFinish, 1, "the binding is retired before the finish")
    }

    func testStoredEvidenceRecoveryDoesNotFinishWhenRecoveryDeletionFails() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let store = RecoveryDeletionFailureStore()
        let recovery = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-a",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .checkout
        )
        XCTAssertTrue(store.save(["customer-a::store-product-1": recovery]))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: store,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()
        let evidence = StoreTransactionEvidence(
            transactionJws: "unretired-jws",
            transactionId: "unretired",
            originalTransactionId: "unretired-original",
            productId: "store-product-1",
            finish: { await finishes.increment() }
        )

        _ = await redeliver(evidence, appAccountToken: token, to: observer)

        XCTAssertEqual(store.load().valueTreatingAbsentAsEmpty([:])!["customer-a::store-product-1"], recovery)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 0)
    }

    func testStoredEvidenceRecoveryFinishesAndCompletesBeforeBackendRetry() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let token = scope.appAccountToken(distinctId: "customer-a")
        let recoveryStore = InMemoryPendingPurchaseStore()
        let recovery = PendingPurchaseRecord(
            scope: scope,
            distinctId: "customer-a",
            appAccountToken: token,
            commercialContext: commercialContext(),
            recordedAt: mocks.dateProvider.now(),
            localEntitlementGrants: [],
            state: .checkout
        )
        XCTAssertTrue(recoveryStore.save(["customer-a::store-product-1": recovery]))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: recoveryStore,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "post-evidence-crash",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            finishRequired: true,
            commercialContext: commercialContext()
        )
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = RecoverySyncAPI(succeeds: false)
        let eventSink = RecoveryEventSink()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: eventSink,
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        let finishes = FinishCounter()

        // StoreKit delivers the unfinished transaction whose entry was saved
        // before the process died, then delivers it again.
        let first = await redeliver(
            StoreTransactionEvidence(
                transactionJws: evidence.transactionJws,
                transactionId: evidence.transactionId,
                originalTransactionId: evidence.originalTransactionId,
                productId: evidence.productId,
                finish: { await finishes.increment() }
            ),
            appAccountToken: token,
            to: observer
        )
        let duplicate = await redeliver(
            StoreTransactionEvidence(
                transactionJws: evidence.transactionJws,
                transactionId: evidence.transactionId,
                originalTransactionId: evidence.originalTransactionId,
                productId: evidence.productId,
                finish: {}
            ),
            appAccountToken: token,
            to: observer
        )

        XCTAssertTrue(first.committed)
        XCTAssertTrue(duplicate.committed)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 1)
        XCTAssertTrue(recoveryStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
        XCTAssertEqual(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])![
                evidence.transactionId
            ]?.finishRequired,
            false
        )
        XCTAssertEqual(api.recordedCustomers, ["customer-a", "customer-a"])
        let completions = eventSink.events.filter {
            $0.name == SystemEventNames.purchaseCompleted
        }
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(
            completions.first?.properties?["placement_id"] as? String,
            "placement-1"
        )
        XCTAssertEqual(
            completions.first?.properties?["product_id"] as? String,
            "product-1"
        )
        XCTAssertEqual(
            completions.first?.properties?["store_product_id"] as? String,
            "store-product-1"
        )
        XCTAssertEqual(
            completions.first?.properties?["experience_id"] as? String,
            "experience-1"
        )
        XCTAssertEqual(
            completions.first?.properties?["display_price"] as? String,
            "$9.99"
        )
        XCTAssertEqual(completions.first?.properties?["price"] as? Double, 9.99)
        XCTAssertEqual(
            completions.first?.properties?["transaction_id"] as? String,
            evidence.transactionId
        )
        XCTAssertEqual(
            completions.first?.properties?["source"] as? String,
            PurchaseOutcomeSource.startupRecovery.rawValue
        )
        XCTAssertEqual(completions.first?.properties?["test_store"] as? Bool, false)
    }

    func testFinishedStoredEvidenceCompletesOnlyOnceAcrossColdRelaunches() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("purchase-completion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidenceStore = TransactionEvidenceStore(
            customStoragePath: root,
            scope: scope
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "finished-before-event",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            finishRequired: false,
            commercialContext: commercialContext()
        )
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "rotated-key")
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        func makeObserver(
            api: RecoverySyncAPI,
            eventSink: RecoveryEventSink
        ) -> TransactionObserver {
            let service = TransactionService(
                productService: mocks.productService,
                transactionObserver: MockTransactionObserver(),
                pendingPurchaseStore: PendingPurchaseStore(
                    customStoragePath: root,
                    scope: scope
                ),
                dateProvider: mocks.dateProvider,
                settings: settings,
                eventSink: eventSink,
                purchaseStorageScope: scope,
                identityService: mocks.identityService
            )
            return TransactionObserver(
                api: api,
                features: features,
                identity: mocks.identityService,
                settings: settings,
                eventSink: eventSink,
                transactionServiceProvider: { service },
                evidenceStore: TransactionEvidenceStore(
                    customStoragePath: root,
                    scope: scope
                ),
                purchaseStorageScope: scope,
                dateProvider: mocks.dateProvider,
                activeStoreOriginalTransactionIDs: { [] }
            )
        }
        let firstEvents = RecoveryEventSink()
        let secondEvents = RecoveryEventSink()
        let finalEvents = RecoveryEventSink()

        await makeObserver(
            api: RecoverySyncAPI(succeeds: false),
            eventSink: firstEvents
        ).retryStoredEvidence()
        await makeObserver(
            api: RecoverySyncAPI(succeeds: false),
            eventSink: secondEvents
        ).retryStoredEvidence()

        XCTAssertNotNil(TransactionEvidenceStore(
            customStoragePath: root,
            scope: scope
        ).load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId])
        XCTAssertEqual(
            firstEvents.events.filter { $0.name == SystemEventNames.purchaseCompleted }.count,
            1
        )
        XCTAssertTrue(secondEvents.events.isEmpty)

        await makeObserver(
            api: RecoverySyncAPI(succeeds: true),
            eventSink: finalEvents
        ).retryStoredEvidence()

        XCTAssertTrue(TransactionEvidenceStore(
            customStoragePath: root,
            scope: scope
        ).load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
        XCTAssertTrue(finalEvents.events.filter {
            $0.name == SystemEventNames.purchaseCompleted
        }.isEmpty)
    }

    func testNinetyOneDayOldUnsyncedConsumableRetriesBeforeBecomingPrunable() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let now = Date(timeIntervalSince1970: 10_000_000)
        let dateProvider = MockDateProvider(initialDate: now)
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        let unsynced = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "unsynced-consumable-jws",
            transactionId: "unsynced-consumable",
            originalTransactionId: "original",
            productId: "product",
            distinctId: "customer-a",
            recordedAt: now.addingTimeInterval(-91 * 24 * 3600),
            isRevoked: false
        )
        XCTAssertTrue(evidenceStore.save([unsynced.transactionId: unsynced]))
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        func makeObserver(api: RecoverySyncAPI) -> TransactionObserver {
            TransactionObserver(
                api: api,
                features: features,
                identity: mocks.identityService,
                settings: settings,
                eventSink: RecoveryEventSink(),
                transactionServiceProvider: { service },
                evidenceStore: evidenceStore,
                purchaseStorageScope: scope,
                dateProvider: dateProvider,
                activeStoreOriginalTransactionIDs: { [] }
            )
        }

        let offlineAPI = RecoverySyncAPI(succeeds: false)
        await makeObserver(api: offlineAPI).retryStoredEvidence()
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![unsynced.transactionId])
        XCTAssertEqual(offlineAPI.recordedCustomers, ["customer-a"])

        let acknowledgedAPI = RecoverySyncAPI(succeeds: true)
        await makeObserver(api: acknowledgedAPI).retryStoredEvidence()
        XCTAssertEqual(acknowledgedAPI.recordedCustomers, ["customer-a"])
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
    }

    func testCompletionIsClaimedOnlyAfterDurableEventCapture() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "capture-order",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            commercialContext: commercialContext()
        )
        let evidenceStore = ControlledTransactionEvidenceStore(
            entries: [evidence.transactionId: evidence],
            saveSucceeds: true
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let events = ControlledRecoveryEventSink(captureSucceeds: false)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )

        func makeObserver() -> TransactionObserver {
            let service = TransactionService(
                productService: mocks.productService,
                transactionObserver: MockTransactionObserver(),
                pendingPurchaseStore: InMemoryPendingPurchaseStore(),
                dateProvider: mocks.dateProvider,
                settings: settings,
                eventSink: events,
                purchaseStorageScope: scope,
                identityService: mocks.identityService
            )
            return TransactionObserver(
                api: RecoverySyncAPI(succeeds: false),
                features: features,
                identity: mocks.identityService,
                settings: settings,
                eventSink: events,
                transactionServiceProvider: { service },
                evidenceStore: evidenceStore,
                purchaseStorageScope: scope,
                dateProvider: mocks.dateProvider,
                activeStoreOriginalTransactionIDs: { [] }
            )
        }

        await makeObserver().retryStoredEvidence()
        XCTAssertNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?
            .completionDeliveredAt)
        XCTAssertTrue(events.captures.isEmpty)

        events.setCaptureSucceeds(true)
        evidenceStore.setSaveSucceeds(false)
        await makeObserver().retryStoredEvidence()
        XCTAssertNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?
            .completionDeliveredAt)
        XCTAssertEqual(events.captures.count, 1)

        evidenceStore.setSaveSucceeds(true)
        await makeObserver().retryStoredEvidence()
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?
            .completionDeliveredAt)
        XCTAssertEqual(events.captures.count, 2)
        XCTAssertEqual(Set(events.captures.map(\.eventId)).count, 1)

        await makeObserver().retryStoredEvidence()
        XCTAssertEqual(events.captures.count, 2)
    }

    func testTerminalBeforeSendDropRetiresPurchaseEvidenceWithoutDelivery() async throws {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "",
            transactionId: "terminal-drop-evidence",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            commercialContext: commercialContext(),
            answeredAt: mocks.dateProvider.now()
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let eventStore = MockEventStore()
        let eventLog = EventLog(
            identity: mocks.identityService,
            dateProvider: mocks.dateProvider,
            apiClient: mocks.nuxieApi,
            store: eventStore
        )
        let configuration = NuxieConfiguration(apiKey: "app-a")
        configuration.beforeSend = { event in
            event.name == SystemEventNames.purchaseCompleted ? nil : event
        }
        try await eventLog.configure(configuration: configuration)
        let events = DurableEventLogSink(eventLog: eventLog)
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: events,
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: RecoveryFeatureRecorder(),
            identity: mocks.identityService,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        await observer.retryStoredEvidence()
        let eventId = await observer.purchaseCompletionEventId(
            transactionId: evidence.transactionId
        )

        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
        XCTAssertEqual(eventStore.stableDroppedIds, Set([eventId]))
        XCTAssertTrue(eventStore.storedEvents.isEmpty)
        XCTAssertTrue(eventStore.pendingIds.isEmpty)
        await eventLog.close()
    }

    func testFailedJourneyCaptureDoesNotBlockIndependentReceiptSync() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "capture-down-syncs",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            commercialContext: commercialContext()
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = RecoverySyncAPI(succeeds: true)
        let events = ControlledRecoveryEventSink(captureSucceeds: false)
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: events,
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        await observer.retryStoredEvidence()

        XCTAssertEqual(api.recordedCustomers, ["customer-a"])
        let retained = evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]
        XCTAssertNotNil(retained)
        XCTAssertEqual(retained?.transactionJws, "")
        XCTAssertNotNil(retained?.answeredAt)
        XCTAssertNil(retained?.completionDeliveredAt)
        XCTAssertEqual(events.routedAttemptCount, 0)
        XCTAssertEqual(events.captureOnlyAttemptCount, 1)
    }

    func testUnmatchedFinishRequiredEvidenceIsNotMarkedFinished() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "still-unfinished",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            finishRequired: true
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = RecoverySyncAPI(succeeds: true)
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { fatalError("no unfinished transaction matched") },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        await observer.retryStoredEvidence()

        let retained = evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]
        XCTAssertEqual(api.recordedCustomers, ["customer-a"])
        XCTAssertNotNil(retained)
        XCTAssertEqual(retained?.finishRequired, true)
        XCTAssertEqual(retained?.transactionJws, "")
        XCTAssertNotNil(retained?.answeredAt)
    }

    func testConcurrentEvidenceRetriesCoalesceReceiptSubmission() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "concurrent-retry",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            appAccountToken: scope.appAccountToken(distinctId: "customer-a")
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = ControlledConcurrentRecoverySyncAPI()
        let projectionDerivations = AsyncCallCounter()
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: evidenceStore,
            descriptorAllowanceProvider: { _ in
                await projectionDerivations.increment()
                return nil
            },
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider
        )

        let firstRetry = Task { await observer.retryStoredEvidence() }
        await api.waitForFirstRequest()
        let concurrentRetry = Task { await observer.retryStoredEvidence() }
        _ = await api.waitForRequestCount(2)
        await api.release()
        await firstRetry.value
        await concurrentRetry.value

        let recordedCustomers = await api.recordedCustomers()
        let derivationCount = await projectionDerivations.count()
        XCTAssertEqual(recordedCustomers, ["customer-a"])
        XCTAssertEqual(derivationCount, 1)
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
    }

    func testConcurrentTransactionSyncsShareOneBackendSubmissionAndEvent() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let api = ControlledConcurrentRecoverySyncAPI()
        let events = RecoveryEventSink()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: .testFixture,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let directCallback = Task {
            await observer.syncTransaction(
                transactionJws: "signed-jws",
                transactionId: "racing-sync",
                productId: "store-product-1",
                originalTransactionId: "original-1"
            )
        }
        await api.waitForFirstRequest()
        let storeUpdate = Task {
            await observer.syncTransaction(
                transactionJws: "signed-jws",
                transactionId: "racing-sync",
                productId: "store-product-1",
                originalTransactionId: "original-1"
            )
        }
        _ = await api.waitForRequestCount(2)
        await api.release()

        let directResult = await directCallback.value
        let updateResult = await storeUpdate.value
        let customers = await api.recordedCustomers()
        XCTAssertTrue(directResult)
        XCTAssertTrue(updateResult)
        XCTAssertEqual(customers, ["customer-a"])
        XCTAssertEqual(
            events.events.filter { $0.name == SystemEventNames.purchaseSynced }.count,
            1
        )
    }

    func testFailedTransactionSyncCanBeRetried() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let api = SequencedRecoverySyncAPI(results: [false, true])
        let events = RecoveryEventSink()
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: NuxieInternalConfiguration().featureCacheTTL
            ),
            identity: mocks.identityService,
            settings: NuxieRuntimeSettings(configuration: configuration),
            eventSink: events,
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: .testFixture,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let first = await observer.syncTransaction(
            transactionJws: "signed-jws",
            transactionId: "retry-sync",
            productId: "store-product-1",
            originalTransactionId: "original-1"
        )
        let second = await observer.syncTransaction(
            transactionJws: "signed-jws",
            transactionId: "retry-sync",
            productId: "store-product-1",
            originalTransactionId: "original-1"
        )
        let requestCount = await api.requests()

        XCTAssertFalse(first)
        XCTAssertTrue(second)
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(
            events.events.filter { $0.name == SystemEventNames.purchaseSynced }.count,
            1
        )
    }

    func testShutdownStopsSuspendedRecoveryBeforeJoiningProfilePrefetch() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope.testFixture
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "shutdown-recovery",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = ShutdownControlledSyncAPI()
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: NuxieInternalConfiguration().featureCacheTTL
            ),
            identity: mocks.identityService,
            settings: NuxieRuntimeSettings(configuration: configuration),
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let profilePrefetch = Task { await observer.retryStoredEvidence() }
        await api.waitUntilStarted()
        await NuxieSDK.stopPurchasesAndAwaitStartupTasks(
            [profilePrefetch],
            stopPurchases: { await observer.stopListening() }
        )
        let wasCancelled = await api.waitForCancellation()
        if !wasCancelled { await api.release() }
        await observer.retryStoredEvidence()
        let requests = await api.requests()

        XCTAssertTrue(wasCancelled)
        XCTAssertEqual(requests, 1)
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId])
    }

    func testDirectSyncResponseAfterStopCannotMutateRetainedEvidenceOrEvents() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope.testFixture
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "sync-across-shutdown",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = ControlledConcurrentRecoverySyncAPI()
        let events = RecoveryEventSink()
        let configuration = NuxieConfiguration(apiKey: "app-a")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let observer = TransactionObserver(
            api: api,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: events,
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let directSync = Task {
            await observer.syncTransaction(
                transactionJws: evidence.transactionJws,
                transactionId: evidence.transactionId,
                productId: evidence.productId,
                originalTransactionId: evidence.originalTransactionId
            )
        }
        await api.waitForFirstRequest()
        let stop = Task { await observer.stopListening() }
        await api.waitForCancellation()
        await api.release()
        await stop.value
        let staleResult = await directSync.value

        XCTAssertFalse(staleResult)
        XCTAssertEqual(
            evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?.transactionJws,
            "signed-jws"
        )
        XCTAssertNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]?.answeredAt)
        XCTAssertTrue(events.events.filter {
            $0.name == SystemEventNames.purchaseSynced
        }.isEmpty)

        let nextSetup = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )
        await nextSetup.retryStoredEvidence()
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
    }

    func testStopListeningJoinsDirectSyncThroughAnInFlightFeatureUpdate() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let features = RecoveryFeatureRecorder()
        await features.suspendNextPurchaseUpdate()
        let observer = TransactionObserver(
            api: FeaturePurchaseSyncAPI(),
            features: features,
            identity: mocks.identityService,
            settings: NuxieRuntimeSettings(
                configuration: NuxieConfiguration(apiKey: "app-a")
            ),
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { fatalError("unused") },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            purchaseStorageScope: .testFixture,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let sync = Task {
            await observer.syncTransaction(
                transactionJws: "signed-jws",
                transactionId: "joined-direct-sync",
                productId: "store-product-1",
                originalTransactionId: "original-1"
            )
        }
        await features.waitForPurchaseUpdate()

        let stopFinished = AsyncCallCounter()
        let stop = Task {
            await observer.stopListening()
            await stopFinished.increment()
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        var stopCount = await stopFinished.count()
        XCTAssertEqual(stopCount, 0)

        await features.releasePurchaseUpdate()
        await stop.value
        let syncResult = await sync.value
        let updateCount = await features.purchaseUpdateCount()
        stopCount = await stopFinished.count()
        XCTAssertFalse(syncResult)
        XCTAssertEqual(updateCount, 1)
        XCTAssertEqual(stopCount, 1)
    }

    func testInactiveCustomerKeepsCompletionContextAfterBackendSync() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-b")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "inactive-owner",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false,
            commercialContext: commercialContext()
        )
        let evidenceStore = InMemoryTransactionEvidenceStore()
        XCTAssertTrue(evidenceStore.save([evidence.transactionId: evidence]))
        let api = RecoverySyncAPI(succeeds: true)
        let events = RecoveryEventSink()
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 300
        )

        func makeObserver() -> TransactionObserver {
            let service = TransactionService(
                productService: mocks.productService,
                transactionObserver: MockTransactionObserver(),
                pendingPurchaseStore: InMemoryPendingPurchaseStore(),
                dateProvider: mocks.dateProvider,
                settings: settings,
                eventSink: events,
                purchaseStorageScope: scope,
                identityService: mocks.identityService
            )
            return TransactionObserver(
                api: api,
                features: features,
                identity: mocks.identityService,
                settings: settings,
                eventSink: events,
                transactionServiceProvider: { service },
                evidenceStore: evidenceStore,
                purchaseStorageScope: scope,
                dateProvider: mocks.dateProvider,
                activeStoreOriginalTransactionIDs: { [] }
            )
        }

        await makeObserver().retryStoredEvidence()
        await makeObserver().retryStoredEvidence()
        let retained = evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId]
        XCTAssertNotNil(retained?.answeredAt)
        XCTAssertNil(retained?.completionDeliveredAt)
        XCTAssertEqual(retained?.transactionJws, "")
        XCTAssertEqual(api.recordedCustomers, ["customer-a"])
        XCTAssertTrue(events.events.filter {
            $0.name == SystemEventNames.purchaseCompleted
        }.isEmpty)

        mocks.identityService.setDistinctId("customer-a")
        await makeObserver().retryStoredEvidence()
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.values.allSatisfy(\.isSettled))
        XCTAssertEqual(api.recordedCustomers, ["customer-a"])
        XCTAssertEqual(events.events.filter {
            $0.name == SystemEventNames.purchaseCompleted
        }.count, 1)
    }

    /// A deletion that cannot be saved turns the outbox off for the rest of
    /// the session, so nothing is written again until the next launch.
    func testFailedEvidenceDeletionTurnsTheOutboxOffForTheSession() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let evidence = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "signed-jws",
            transactionId: "delete-retry",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: mocks.dateProvider.now(),
            isRevoked: false
        )
        let evidenceStore = ControlledTransactionEvidenceStore(
            entries: [evidence.transactionId: evidence],
            saveSucceeds: false
        )
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let observer = TransactionObserver(
            api: RecoverySyncAPI(succeeds: true),
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        let firstRemoval = await observer.removeEvidence(
            transactionId: evidence.transactionId
        )
        XCTAssertFalse(firstRemoval)
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId])
        evidenceStore.setSaveSucceeds(true)
        let secondRemoval = await observer.removeEvidence(
            transactionId: evidence.transactionId
        )
        XCTAssertFalse(secondRemoval, "the outbox stays off for the session")
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![evidence.transactionId])
    }

    func testExpiredEvidencePruneRetriesDurableSave() async {
        let mocks = MockFactory.shared
        mocks.identityService.setDistinctId("customer-a")
        let scope = PurchaseStorageScope(
            appIdentifierHash: "app-a",
            environment: "production",
            storeEnvironment: .appStore
        )
        let expired = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "expired-jws",
            transactionId: "expired-retry",
            originalTransactionId: "original-1",
            productId: "store-product-1",
            distinctId: "customer-a",
            recordedAt: Date(timeIntervalSince1970: 0),
            isRevoked: false,
            answeredAt: Date(timeIntervalSince1970: 1)
        )
        let evidenceStore = ControlledTransactionEvidenceStore(
            entries: [expired.transactionId: expired],
            saveSucceeds: false
        )
        let api = RecoverySyncAPI(succeeds: true)
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "app-a")
        )
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: MockTransactionObserver(),
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: RecoveryEventSink(),
            purchaseStorageScope: scope,
            identityService: mocks.identityService
        )
        let observer = TransactionObserver(
            api: api,
            features: FeatureService(
                api: mocks.nuxieApi,
                identity: mocks.identityService,
                profile: mocks.profileService,
                dateProvider: mocks.dateProvider,
                featureInfo: FeatureInfo(),
                cacheTTL: 300
            ),
            identity: mocks.identityService,
            settings: settings,
            eventSink: RecoveryEventSink(),
            transactionServiceProvider: { service },
            evidenceStore: evidenceStore,
            purchaseStorageScope: scope,
            dateProvider: mocks.dateProvider,
            activeStoreOriginalTransactionIDs: { [] }
        )

        await observer.retryStoredEvidence()
        XCTAssertNotNil(evidenceStore.load().valueTreatingAbsentAsEmpty([:])![expired.transactionId])
        XCTAssertTrue(api.recordedCustomers.isEmpty)

        evidenceStore.setSaveSucceeds(true)
        await observer.retryStoredEvidence()
        XCTAssertTrue(evidenceStore.load().valueTreatingAbsentAsEmpty([:])!.isEmpty)
        XCTAssertTrue(api.recordedCustomers.isEmpty)
    }
}

private final class RestoreRefreshAPI: PurchaseSynchronizing, @unchecked Sendable {
    private let lock = NSLock()
    struct Request: Equatable {
        let jwt: String
        let distinctId: String
        var reason: PurchaseSyncReason = .restore
        var customerKind: PurchaseCustomerKind = .identified
    }
    private var storage: [Request] = []
    private var refusedCustomers: Set<String> = []
    var calls: Int { lock.withLock { storage.count } }
    var requests: [Request] { lock.withLock { storage } }
    /// Answers this customer's sends with the server's ownership conflict.
    func refuse(_ distinctId: String) { _ = lock.withLock { refusedCustomers.insert(distinctId) } }
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let transactionJwt = request.transactionJwt
        let distinctId = request.distinctId
        let refused = lock.withLock { () -> Bool in
            storage.append(.init(jwt: transactionJwt, distinctId: distinctId,
                reason: request.reason, customerKind: request.customerKind))
            return refusedCustomers.contains(distinctId)
        }
        if refused {
            throw NuxieNetworkError.httpError(statusCode: 409,
                message: "App Store purchase conflicts with retained ownership",
                code: "app_store_purchase_conflict")
        }
        return PurchaseResponse(success: true, customerId: distinctId,
            features: [PurchaseFeature(id: "feature-1", extId: "pro", type: .boolean,
                allowed: true, balance: nil, unlimited: false)], error: nil)
    }
}

private actor HeldRestoreRefreshAPI: PurchaseSynchronizing {
    let onCall: @Sendable () -> Void
    private(set) var requests: [String] = []
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(onCall: @escaping @Sendable () -> Void) { self.onCall = onCall }
    func syncTransaction(_ request: PurchaseRequest) async throws -> PurchaseResponse {
        let transactionJwt = request.transactionJwt
        let distinctId = request.distinctId
        requests.append("\(transactionJwt):\(distinctId)")
        onCall()
        if !released { await withCheckedContinuation { waiters.append($0) } }
        return PurchaseResponse(success: true, customerId: distinctId, features: [], error: nil)
    }
    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
