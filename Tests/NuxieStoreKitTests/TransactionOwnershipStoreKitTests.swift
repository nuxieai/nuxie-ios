import XCTest
@testable import Nuxie

final class TransactionOwnershipStoreKitTests: NativeStoreKitTestCase {
    func testFullModeFinishesVerifiedNativePurchase() async throws {
        let fixture = NativeStoreKitServiceFixture(mode: .full)
        let product = try await fixture.preparedProduct(from: store)

        try await fixture.service.purchase(product)

        let stored = fixture.evidenceStore.load().valueTreatingAbsentAsEmpty([:]) ?? [:]
        let evidence = try XCTUnwrap(stored.values.first)
        XCTAssertEqual(evidence.productId, product.storeProductId)
        XCTAssertFalse(evidence.finishRequired)
        let callCount = await fixture.api.callCount()
        XCTAssertEqual(callCount, 1)
        try await store.assertEventuallyUnfinished(
            transactionId: evidence.transactionId,
            exists: false
        )
    }

    func testObserverModeLeavesVerifiedNativePurchaseUnfinished() async throws {
        let fixture = NativeStoreKitServiceFixture(mode: .observer)
        let product = try await fixture.preparedProduct(from: store)

        try await fixture.service.purchase(product)

        let stored = fixture.evidenceStore.load().valueTreatingAbsentAsEmpty([:]) ?? [:]
        let evidence = try XCTUnwrap(stored.values.first)
        XCTAssertFalse(evidence.finishRequired)
        try await store.assertEventuallyUnfinished(
            transactionId: evidence.transactionId,
            exists: true
        )
    }

    func testFullModeRecoversAndFinishesObserverModeUnfinishedPurchase() async throws {
        let fixture = NativeStoreKitServiceFixture(mode: .observer)
        let product = try await fixture.preparedProduct(from: store)
        _ = try await fixture.service.purchase(product)

        let stored = fixture.evidenceStore.load().valueTreatingAbsentAsEmpty([:]) ?? [:]
        let evidence = try XCTUnwrap(stored.values.first)
        try await store.assertEventuallyUnfinished(
            transactionId: evidence.transactionId,
            exists: true
        )

        // Switching to `.full` mode and running recovery finishes the unfinished StoreKit transaction.
        fixture.settings.setPurchaseHandlingMode(.full)
        _ = fixture.evidenceStore.save([:])
        let api = StoreKitRecordingSyncAPI()
        let recoveringObserver = fixture.makeRecoveryObserver(api: api)
        await recoveringObserver.recoverAndFlush()

        let apiCallCount = await api.callCount()
        XCTAssertEqual(apiCallCount, 1)
        try await store.assertEventuallyUnfinished(
            transactionId: evidence.transactionId,
            exists: false
        )
    }

    func testProviderDelegateRemainsSoleReceiptAndFinishOwner() async throws {
        let delegate = StoreKitProviderPurchaseDelegate()
        let fixture = NativeStoreKitServiceFixture(
            mode: .full,
            delegate: delegate
        )
        let product = try await fixture.preparedProduct(from: store)

        _ = try await fixture.service.purchase(product)
        let transactionId = try XCTUnwrap(delegate.transactionId)

        XCTAssertEqual(delegate.purchaseCallCount, 1)
        XCTAssertEqual(store.transactionCount(for: .consumable), 1)
        let apiCallCount = await fixture.api.callCount()
        XCTAssertEqual(apiCallCount, 0)
        try await store.assertEventuallyUnfinished(
            transactionId: transactionId,
            exists: true
        )
    }
}
