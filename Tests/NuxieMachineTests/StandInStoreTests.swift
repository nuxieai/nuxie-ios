#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import NuxieMachine
import NuxieMachineTestSupport

/// The stand-in store answers each ask of `product` with the products the
/// parent's own stand-in answers, in the same order.
final class StandInStoreTests: XCTestCase {
    private static func call(_ externName: String, counter: UInt64) -> NuxieMachineCall {
        NuxieMachineCall(id: NuxieMachineCallID(record: 1, generation: 1, counter: counter),
                         externName: externName, awaited: false, place: .client)
    }

    /// The ids Stillwater's `product` reads ask for, in the order its
    /// `main.nux` declares them, which is the order the reads ask.
    private static func stillwaterProductIDs() throws -> [String] {
        let url = try XCTUnwrap(Bundle(for: StandInStoreTests.self).url(
            forResource: "main", withExtension: "nux", subdirectory: "stillwater"),
            "the test bundle carries stillwater/main.nux")
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            guard let start = line.range(of: "= product(ios=\"") else { return nil }
            let rest = line[start.upperBound...]
            return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
        }
    }

    /// The stand-in answers each `product` ask with the thirteen fields of
    /// `nuxie/store`'s `Product` (`NuxStore.ProductField` order), `trial_days`
    /// and the six offer fields as `none`, and wraps back to the first on the
    /// fourth ask.
    func testTheStandInAnswersEachProductAskWithTheParentsProductsInOrder() async throws {
        let ids = try Self.stillwaterProductIDs()
        XCTAssertEqual(ids, ["stillwater.pro.yearly", "stillwater.pro.monthly", "stillwater.pro.yearly.offer"])
        let noOffer: [NuxieMachineValue] = [.nothing, .nothing, .nothing, .nothing, .nothing, .nothing]
        let parent: [[NuxieMachineValue]] = [
            [.text(ids[0]), .text("Yearly"), .text("$59.99"), .text("year"), .nothing, .text("$5.00"), .bool(false)]
                + noOffer,
            [.text(ids[1]), .text("Monthly"), .text("$9.99"), .text("month"), .nothing, .text("$9.99"), .bool(false)]
                + noOffer,
            [.text(ids[2]), .text("Tonight only"), .text("$39.99"), .text("year"), .nothing, .text("$3.33"),
             .bool(false)] + noOffer,
        ]
        let store = NuxieMachineStandInStore()
        var answers: [NuxieMachineReply] = []
        for counter in 1...4 {
            answers.append(try await store.perform(Self.call("product", counter: UInt64(counter))).value)
        }
        XCTAssertEqual(answers, (parent + [parent[0]]).map { .answer($0) })
    }

    /// `purchase` and `restore` still fail, and every other name is still a
    /// fault, a product ask between them changing neither.
    func testTheStandInStillFailsAPurchaseAndRefusesAnyOtherName() async throws {
        let store = NuxieMachineStandInStore()
        _ = try await store.perform(Self.call("product", counter: 1)).value
        let purchase = try await store.perform(Self.call("purchase", counter: 2)).value
        XCTAssertEqual(purchase, .purchase(.failed))
        let restore = try await store.perform(Self.call("restore", counter: 3)).value
        XCTAssertEqual(restore, .purchase(.failed))
        do {
            _ = try await store.perform(Self.call("products", counter: 4)).value
            XCTFail("the stand-in performed products")
        } catch let fault as NuxieMachineStoreFault {
            XCTAssertEqual(fault, .unknownExtern("products"))
        }
    }
}
#endif
