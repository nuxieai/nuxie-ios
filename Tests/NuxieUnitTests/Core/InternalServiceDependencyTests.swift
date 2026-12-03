import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

final class InternalServiceDependencyTests: XCTestCase {
    private final class EventSink: SystemEventSink, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [(String, [String: Any]?)] = []

        func emit(_ name: String, properties: [String: Any]?) {
            lock.lock()
            storage.append((name, properties))
            lock.unlock()
        }

        var names: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage.map(\.0)
        }
    }

    @MainActor
    func testRuntimeControllerUsesInjectedEventSinkWithoutSDKSetup() {
        let sink = EventSink()
        let controller = MockExperienceViewController(systemEventSink: sink)

        controller.emitSystemEvent("runtime_event", properties: ["source": "test"])

        XCTAssertEqual(sink.names, ["runtime_event"])
    }

    func testPurchaseServicesConstructFromNarrowCapabilitiesWithoutSDKSetup() async {
        let mocks = MockFactory.shared
        let configuration = NuxieConfiguration(apiKey: "isolated")
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let sink = EventSink()
        let serviceBox = LateBound<TransactionService>()
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: mocks.identityService,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let observer = TransactionObserver(
            api: mocks.nuxieApi,
            features: features,
            identity: mocks.identityService,
            settings: settings,
            eventSink: sink,
            transactionServiceProvider: { serviceBox.get() }
        )
        let nativePurchaseAdapter = MockNativeStoreKitPurchaseAdapter()
        nativePurchaseAdapter.configureCancelled()
        let service = TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: sink,
            nativePurchaseAdapter: nativePurchaseAdapter
        )
        serviceBox.set(service)

        do {
            let appStoreProduct = MockStoreProduct(
                id: "product",
                displayName: "Product",
                price: 1,
                displayPrice: "$1"
            )
            var product = StoreProduct(
                productId: "product",
                placementId: "placement",
                name: appStoreProduct.displayName,
                price: appStoreProduct.displayPrice,
                period: nil,
                appStoreProduct: appStoreProduct
            )
            product.purchaseContext = PurchaseCommercialContext(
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
                storeProductId: appStoreProduct.id
            )
            _ = try await service.purchase(product)
            XCTFail("purchase should surface the native adapter outcome")
        } catch StoreKitError.purchaseCancelled {
            XCTAssertTrue(sink.names.isEmpty)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testTransactionObserverReturnsOnlyActiveCurrentEntitlementProductIds() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        let serviceBox = LateBound<TransactionService>()
        let ownership = InMemoryPurchaseAccountOwnershipStore()
        let evidence = InMemoryTransactionEvidenceStore()
        let settings = NuxieRuntimeSettings(
            configuration: NuxieConfiguration(apiKey: "entitlement-snapshot")
        )
        let features = FeatureService(
            api: mocks.nuxieApi,
            identity: identity,
            profile: mocks.profileService,
            dateProvider: mocks.dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: NuxieInternalConfiguration().featureCacheTTL
        )
        let token = PurchaseStorageScope.testFixture.appAccountToken(
            distinctId: identity.getDistinctId()
        )
        let legacyToken = UUID()
        XCTAssertTrue(ownership.upsert(.init(
            scope: .testFixture, appAccountToken: legacyToken,
            distinctId: identity.getDistinctId()
        )))
        evidence.save(["transaction-conflict": StoredTransactionEvidence(
            transactionJws: "verified", transactionId: "transaction-conflict",
            originalTransactionId: "original-conflict", productId: "conflict",
            distinctId: "previous-customer", recordedAt: Date(), isRevoked: false
        )])
        let currentEntitlements = [
            recoveryItem(productId: "active", appAccountToken: token),
            recoveryItem(productId: "revoked", appAccountToken: token, isRevoked: true),
            recoveryItem(productId: "upgraded", appAccountToken: token, isUpgraded: true),
            recoveryItem(productId: "active", appAccountToken: token),
            recoveryItem(productId: "unattributed"),
            recoveryItem(productId: "legacy", appAccountToken: legacyToken),
            recoveryItem(productId: "conflict", appAccountToken: token),
        ]
        let observer = TransactionObserver(
            api: mocks.nuxieApi,
            features: features,
            identity: identity,
            settings: settings,
            eventSink: EventSink(),
            transactionServiceProvider: { serviceBox.get() },
            evidenceStore: evidence,
            recoverySources: StoreTransactionRecoverySources(
                unfinished: { [] },
                currentEntitlements: { currentEntitlements }
            )
        )

        serviceBox.set(TransactionService(
            productService: mocks.productService,
            transactionObserver: observer,
            pendingPurchaseStore: InMemoryPendingPurchaseStore(),
            accountOwnershipStore: ownership,
            dateProvider: mocks.dateProvider,
            settings: settings,
            eventSink: EventSink()
        ))
        let productIds = await observer.currentEntitledStoreProductIds()
        // Only the current customer's account token makes a StoreKit
        // entitlement theirs. A token another table maps to them, or a local
        // entry naming someone else, decides nothing: the server owns that.
        XCTAssertEqual(productIds, ["active", "conflict"])

        identity.setDistinctId("next-customer")
        let nextCustomerProducts = await observer.currentEntitledStoreProductIds()
        XCTAssertTrue(nextCustomerProducts.isEmpty)
    }

    func testStoreEntitlementSnapshotRejectsIdentityRoundTripDuringScan() async {
        let mocks = MockFactory.shared
        let identity = MockIdentityService()
        let originalId = identity.getDistinctId()
        let token = PurchaseStorageScope.testFixture.appAccountToken(distinctId: originalId)
        let item = recoveryItem(productId: "active", appAccountToken: token)
        let observer = TransactionObserver(
            api: mocks.nuxieApi,
            features: FeatureService(
                api: mocks.nuxieApi, identity: identity, profile: mocks.profileService,
                dateProvider: mocks.dateProvider, featureInfo: FeatureInfo(),
                cacheTTL: NuxieInternalConfiguration().featureCacheTTL
            ),
            identity: identity,
            settings: NuxieRuntimeSettings(configuration: NuxieConfiguration(apiKey: "identity-scan")),
            eventSink: EventSink(),
            transactionServiceProvider: { fatalError("deterministic ownership needs no lookup") },
            evidenceStore: InMemoryTransactionEvidenceStore(),
            recoverySources: StoreTransactionRecoverySources(
                unfinished: { [] },
                currentEntitlements: {
                    identity.setDistinctId("another-customer")
                    identity.setDistinctId(originalId)
                    return [item]
                }
            )
        )
        let products = await observer.currentEntitledStoreProductIds()
        XCTAssertTrue(products.isEmpty)
    }

    func testCoreWiresEachProductAuthorityAdmissionToOneLifecycleGatedRecovery() async throws {
        let configuration = NuxieConfiguration(apiKey: "authority-admission")
        let observer = MockTransactionObserver()
        var overrides = NuxieCoreOverrides()
        overrides.transactionObserver = observer
        overrides.experiencePreparationSuspended = true
        let core = NuxieCore(
            configuration: configuration,
            overrides: overrides
        )
        let snapshot = JourneyProfileCatalog.Snapshot(
            profile: TestJourneyProfile.response().planeProfile,
            releasesByDigest: [:]
        )

        let firstProfile = try await core.experiences.prepareJourneyProfile(snapshot)
        let firstProfileCommitted = await core.experiences.commitJourneyProfile(
            firstProfile,
            generation: 1,
            admission: nil
        )
        XCTAssertTrue(firstProfileCommitted)
        for _ in 0..<100 where await observer.profileReadyRecoveryCalls == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let firstAdmissionCalls = await observer.profileReadyRecoveryCalls
        XCTAssertEqual(firstAdmissionCalls, 1)

        let repeatedProfile = try await core.experiences.prepareJourneyProfile(snapshot)
        let repeatedProfileCommitted = await core.experiences.commitJourneyProfile(
            repeatedProfile,
            generation: 2,
            admission: nil
        )
        XCTAssertTrue(repeatedProfileCommitted)
        try await Task.sleep(nanoseconds: 25_000_000)
        let repeatedAdmissionCalls = await observer.profileReadyRecoveryCalls
        XCTAssertEqual(repeatedAdmissionCalls, 1)

        await observer.stopListening()
        await core.experiences.clearCache()
        let postStopProfile = try await core.experiences.prepareJourneyProfile(snapshot)
        let postStopProfileCommitted = await core.experiences.commitJourneyProfile(
            postStopProfile,
            generation: 3,
            admission: nil
        )
        XCTAssertTrue(postStopProfileCommitted)
        try await Task.sleep(nanoseconds: 25_000_000)
        let postStopCalls = await observer.profileReadyRecoveryCalls
        XCTAssertEqual(postStopCalls, 1)
    }

    func testCoreBindsTransactionServiceBeforeDeliveringPendingAuthorityAdmission() async throws {
        let configuration = NuxieConfiguration(apiKey: "eager-authority-admission")
        let customStoragePath = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        configuration.testingOverrides.customStoragePath = customStoragePath
        defer { try? FileManager.default.removeItem(at: customStoragePath) }
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let source = RecoveryTransactionSourceProbe()
        let finishes = FinishCounter()
        await source.setUnfinished([StoreTransactionRecoveryItem(
            update: VerifiedStoreTransactionUpdate(
                transactionId: "eager-authority-transaction",
                originalTransactionId: "eager-authority-original",
                productId: "eager-authority-product",
                appAccountToken: nil,
                isRevoked: false,
                isUpgraded: false,
                finish: { await finishes.increment() }
            ),
            jwsRepresentation: "eager-authority-jws"
        )])
        let sink = EventSink()
        var overrides = NuxieCoreOverrides()
        overrides.api = MockNuxieApi()
        overrides.identity = identity
        let experiences = MockExperienceService()
        experiences.configureEagerProductAuthorityAdmission(.readyNoMatch)
        overrides.experiences = experiences
        overrides.systemEvents = sink
        overrides.transactionRecoverySources = StoreTransactionRecoverySources(
            unfinished: { await source.unfinishedItems() },
            currentEntitlements: { await source.currentEntitlementItems() }
        )

        let core = NuxieCore(configuration: configuration, overrides: overrides)
        // Finishing the unfinished item happens before the recovery pump scans
        // current entitlements. Waiting only for `finish` races the very next
        // actor hop and made this assertion intermittently observe zero on CI.
        for _ in 0..<100 {
            let reads = await source.readCounts()
            let finishCount = await finishes.count()
            let syncedCount = sink.names.filter {
                $0 == SystemEventNames.purchaseSynced
            }.count
            if reads.unfinished == 1,
               reads.currentEntitlements == 1,
               finishCount == 1,
               syncedCount == 1 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let reads = await source.readCounts()
        XCTAssertEqual(reads.unfinished, 1)
        XCTAssertEqual(reads.currentEntitlements, 1)
        let finishCount = await finishes.count()
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(sink.names.filter { $0 == SystemEventNames.purchaseSynced }.count, 1)
        await core.transactionObserver.stopListening()
    }

    private func recoveryItem(
        productId: String,
        appAccountToken: UUID? = nil,
        isRevoked: Bool = false,
        isUpgraded: Bool = false
    ) -> StoreTransactionRecoveryItem {
        StoreTransactionRecoveryItem(
            update: VerifiedStoreTransactionUpdate(
                transactionId: "transaction-\(productId)",
                originalTransactionId: "original-\(productId)",
                productId: productId,
                appAccountToken: appAccountToken,
                isRevoked: isRevoked,
                isUpgraded: isUpgraded,
                finish: {}
            ),
            jwsRepresentation: "jws-\(productId)"
        )
    }
}
