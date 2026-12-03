#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import NuxieMachine
import XCTest

/// `nuxie/store`'s calls reach the app's store by what their arguments name,
/// and its answers come back in `Product`'s field order. The oracle is the
/// fake store's own record of what it was asked and what it holds.
final class NuxStoreTests: XCTestCase {
    private actor FakeStore: NuxStoreService {
        var products: [String: NuxStoreProduct] = [:]
        var productError: Error?
        var purchaseStatus: NuxPurchaseStatus = .completed
        private(set) var asked: [String] = []

        init(products: [NuxStoreProduct] = [], productError: Error? = nil, purchaseStatus: NuxPurchaseStatus = .completed) {
            self.products = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
            self.productError = productError
            self.purchaseStatus = purchaseStatus
        }

        func product(id: String) async throws -> NuxStoreProduct? {
            asked.append("product \(id)")
            if let productError { throw productError }
            return products[id]
        }

        func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
            asked.append("purchase \(id) for \(person) from \(publication.experienceVersionId)")
            return purchaseStatus
        }

        func restore(for person: UInt64) async -> NuxPurchaseStatus {
            asked.append("restore for \(person)")
            return purchaseStatus
        }
    }

    /// The person the store's record runs for.
    private static let her: UInt64 = 0x5eed

    /// The version the store's record runs.
    private static let version = try! JSONDecoder().decode(NuxPublication.self, from: Data("""
        {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_paywall", "experienceVersionId": "ver_paywall_3",
         "versionNumber": 3, "environment": "test", "appPlatformId": "app_ios", "buildId": "build_3",
         "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
         "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
         "assets": []}
        """.utf8))

    private static let yearly = NuxStoreProduct(
        id: "com.example.pro.yearly", title: "Pro Yearly", price: "$59.99", period: "year",
        trialDays: 7, perMonth: "$4.99", owned: false)
    private static let lifetime = NuxStoreProduct(
        id: "com.example.pro.lifetime", title: "Pro Lifetime", price: "$149.99", period: "",
        trialDays: nil, perMonth: nil, owned: true)

    private static func call(_ extern: String, _ arguments: [NuxieMachineField] = []) -> NuxieMachineCall {
        NuxieMachineCall(id: NuxieMachineCallID(record: 1, generation: 1, counter: 1),
                         externName: extern, awaited: true, place: .client, arguments: arguments)
    }

    func testProductAnswersTheProductItsIosArgumentNamesInProductOrder() async throws {
        let store = FakeStore(products: [Self.yearly, Self.lifetime])
        let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxieMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxieMachineField(name: "android", value: .text("pro_yearly")),
        ])).value
        XCTAssertEqual(reply, .answer([
            .text("com.example.pro.yearly"), .text("Pro Yearly"), .text("$59.99"), .text("year"),
            .number(7), .text("$4.99"), .bool(false),
        ]))
        let asked = await store.asked
        XCTAssertEqual(asked, ["product com.example.pro.yearly"])
    }

    func testAnOptionalWithNothingInItIsNone() async throws {
        let store = FakeStore(products: [Self.lifetime])
        let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxieMachineField(name: "ios", value: .text("com.example.pro.lifetime")),
        ])).value
        XCTAssertEqual(reply, .answer([
            .text("com.example.pro.lifetime"), .text("Pro Lifetime"), .text("$149.99"), .text(""),
            .nothing, .nothing, .bool(true),
        ]))
    }

    func testAProductTheStoreDoesNotHaveIsRefused() async throws {
        let reply = try await NuxStore(service: FakeStore(), person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxieMachineField(name: "ios", value: .text("com.example.missing")),
        ])).value
        guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
        XCTAssertEqual(failure.code, .refused)
        XCTAssertEqual(failure.reason, "no-product")
    }

    func testNoIosArgumentIsRefusedWithoutAskingTheStore() async throws {
        let store = FakeStore(products: [Self.yearly])
        let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxieMachineField(name: "android", value: .text("pro_yearly")),
        ])).value
        guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
        XCTAssertEqual(failure.code, .refused)
        let asked = await store.asked
        XCTAssertEqual(asked, [])
    }

    func testNoConnectionIsOfflineRunningOutOfTimeIsTimeoutAndAnythingElseIsError() async throws {
        let cases: [(any Error, NuxieMachineFailureCode)] = [
            (NuxStoreFailure.offline, .offline), (NuxStoreFailure.timeout, .timeout),
            (NuxStoreFailure.other("the store is closed"), .error), (CocoaError(.fileReadUnknown), .error),
        ]
        for (thrown, expected) in cases {
            let store = FakeStore(productError: thrown)
            let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
                NuxieMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            ])).value
            guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
            XCTAssertEqual(failure.code, expected)
        }
    }

    func testPurchaseBuysTheIdOfTheProductItIsHandedForItsRecordsPersonFromItsVersion() async throws {
        let store = FakeStore(purchaseStatus: .cancelled)
        let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("purchase", [
            NuxieMachineField(name: "product", value: .shape([
                NuxieMachineField(name: "id", value: .text("com.example.pro.yearly")),
                NuxieMachineField(name: "title", value: .text("Pro Yearly")),
            ])),
        ])).value
        XCTAssertEqual(reply, NuxieMachineReply.purchase(.cancelled))
        let asked = await store.asked
        XCTAssertEqual(asked, ["purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3"])
    }

    func testRestoreIsForItsRecordsPersonAndAnswersTheStoresStatus() async throws {
        let store = FakeStore(purchaseStatus: .pending)
        let reply = try await NuxStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("restore")).value
        XCTAssertEqual(reply, NuxieMachineReply.purchase(.pending))
        let asked = await store.asked
        XCTAssertEqual(asked, ["restore for \(Self.her)"])
    }

    func testAnyOtherExternIsAFault() async {
        do {
            _ = try await NuxStore(service: FakeStore(), person: Self.her, publication: Self.version).perform(Self.call("refund")).value
            XCTFail("an unknown extern was answered")
        } catch {
            XCTAssertEqual(error as? NuxieMachineStoreFault, .unknownExtern("refund"))
        }
    }
}
#endif
