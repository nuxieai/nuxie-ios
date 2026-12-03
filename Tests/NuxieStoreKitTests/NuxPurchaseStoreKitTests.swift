import Foundation
import StoreKit
import XCTest
@testable import Nuxie

/// A Nux Experience's purchase, through the SDK's store as the Experience
/// reaches it, against StoreKit Test: checkout opens for the App Store
/// product, the transaction carries the buyer's account token, and the
/// purchase is offered by the Experience's version. The oracle is the
/// `.storekit` configuration, the version written here and the account
/// token the purchase scope gives the buyer.
final class NuxPurchaseStoreKitTests: NativeStoreKitTestCase {
    /// A version of a Nux Experience, as its profile lists it.
    private static func paywall() throws -> NuxPublication {
        try JSONDecoder().decode(NuxPublication.self, from: Data("""
            {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_paywall",
             "experienceVersionId": "ver_paywall_3", "versionNumber": 3, "environment": "test",
             "appPlatformId": "app_ios", "buildId": "build_3",
             "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
             "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
             "assets": []}
            """.utf8))
    }

    /// Buys `id` through the SDK's store, for the fixture's person, from
    /// version 3. StoreKit Test is asked for the product first, so it has
    /// loaded the configuration before checkout fetches it.
    private func buy(
        _ id: NativeStoreKitTestProduct,
        with fixture: NativeStoreKitServiceFixture
    ) async throws -> NuxPurchaseStatus {
        _ = try await store.product(id: id)
        let person = try XCTUnwrap(fixture.identity.distinctIdAndPerson().person)
        let version = try Self.paywall()
        let nuxStore = NuxieStoreService(products: ProductService(), transactions: fixture.service)
        return await nuxStore.purchase(id: id.rawValue, for: person, from: version)
    }

    func testAPurchaseCompletesForTheBuyerOfferedByItsVersion() async throws {
        let fixture = NativeStoreKitServiceFixture(mode: .full)

        let status = try await buy(.lifetime, with: fixture)

        XCTAssertEqual(status, .completed)
        let outcomes = await fixture.directObserver.committedOutcomes
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.kind, .verified)
        XCTAssertEqual(outcomes.first?.distinctId, NativeStoreKitServiceFixture.customerId)
        XCTAssertEqual(outcomes.first?.experienceVersionId, "ver_paywall_3")
        XCTAssertEqual(outcomes.first?.storeProductId, NativeStoreKitTestProduct.lifetime.rawValue)
        XCTAssertNil(outcomes.first?.placementId)
        let latest = await Transaction.latest(for: NativeStoreKitTestProduct.lifetime.rawValue)
        guard case .verified(let transaction)? = latest else {
            return XCTFail("no verified transaction for the product")
        }
        XCTAssertEqual(
            transaction.appAccountToken,
            fixture.scope.appAccountToken(distinctId: NativeStoreKitServiceFixture.customerId)
        )
    }

    func testAskToBuyIsPending() async throws {
        store.enableAskToBuy()

        let status = try await buy(.consumable, with: NativeStoreKitServiceFixture(mode: .full))

        XCTAssertEqual(status, .pending)
    }

    func testAPurchaseTheStoreRefusesFails() async throws {
        try await store.failPurchases()

        let status = try await buy(.consumable, with: NativeStoreKitServiceFixture(mode: .full))

        XCTAssertEqual(status, .failed)
        XCTAssertEqual(store.transactionCount(for: .consumable), 0)
    }

    func testACancelledPurchaseIsCancelled() async throws {
        try await store.simulateUserCancellation()

        let status = try await buy(.consumable, with: NativeStoreKitServiceFixture(mode: .full))

        XCTAssertEqual(status, .cancelled)
        XCTAssertEqual(store.transactionCount(for: .consumable), 0)
    }
}
