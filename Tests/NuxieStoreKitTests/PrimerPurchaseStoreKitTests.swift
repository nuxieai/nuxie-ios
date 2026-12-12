import Foundation
import StoreKit
import XCTest
@testable import Nuxie

final class PrimerPurchaseStoreKitTests: NativeStoreKitTestCase {
    private static func paywall() throws -> PrimerPublication {
        try JSONDecoder().decode(PrimerPublication.self, from: Data("""
            {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_paywall",
             "experienceVersionId": "ver_paywall_3", "versionNumber": 3, "environment": "test",
             "appPlatformId": "app_ios", "buildId": "build_3",
             "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
             "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
             "assets": []}
            """.utf8))
    }

    private func buy(
        _ id: NativeStoreKitTestProduct,
        with fixture: NativeStoreKitServiceFixture
    ) async throws -> PrimerPurchaseStatus {
        _ = try await store.product(id: id)
        let person = fixture.identity.distinctIdAndPerson().person
        let version = try Self.paywall()
        let nuxStore = NuxieStoreService(products: ProductService(), transactions: fixture.service)
        return await nuxStore.purchase(id: id.rawValue, for: person, from: version)
    }

    func testAPurchaseCompletesForTheBuyerOfferedByItsVersion() async throws {
        let fixture = NativeStoreKitServiceFixture(mode: .full)

        let status = try await buy(.lifetime, with: fixture)

        XCTAssertEqual(status, .completed)
        let stored = fixture.evidenceStore.load().valueTreatingAbsentAsEmpty([:]) ?? [:]
        XCTAssertEqual(stored.count, 1)
        let evidence = try XCTUnwrap(stored.values.first)
        XCTAssertEqual(evidence.distinctId, NativeStoreKitServiceFixture.customerId)
        XCTAssertEqual(evidence.commercialContext?.experienceVersionId, "ver_paywall_3")
        XCTAssertEqual(evidence.productId, NativeStoreKitTestProduct.lifetime.rawValue)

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
