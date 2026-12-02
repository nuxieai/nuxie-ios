#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import NuxieMachine

/// STAND-IN for a store. It buys nothing and talks to no store: it answers
/// `purchase` and `restore` with a `Purchase` whose status is `failed`, each
/// ask of `product` with the next of three products, and any other extern
/// with a fault. A real store replaces it in a later slice.
///
/// A call carries no arguments yet, so the stand-in cannot tell which
/// product was asked for. It answers the asks in the order they come, as
/// nux-machine-capi's `paywall.rs` `PRODUCTS` answers Stillwater's three
/// reads, with that file's values: the yearly plan, the monthly plan, then
/// the evening offer, none of them owned (`stand_in.rs` leaves each
/// `product` read to the store). The fourth ask is answered as the first.
/// That wrap is what gives a plan started again the right answers: a host
/// that keeps one store across starts sees each Stillwater start ask for
/// its three in the same order, so each start reads the same three. A plan
/// that asks for a different number of products gets its answers by
/// position only, whatever it asked for, since a call's arguments are not
/// carried yet ([UNIV-6492](https://universe.basis.dev/issue/UNIV-6492)).
package final class NuxieMachineStandInStore: NuxieMachineStore, @unchecked Sendable {
    /// A `Product` as this store answers it: each field of nuxie/store's
    /// `Product`, in its order.
    package struct Product: Equatable, Sendable {
        package let id: String
        package let title: String
        package let price: String
        package let period: String
        package let trialDays: Double
        package let perMonth: String
        package let owned: Bool

        /// The answer's fields: `id`, `title`, `price`, `period`,
        /// `trial_days`, `per_month`, `owned`.
        package var reply: NuxieMachineReply {
            .answer([.text(id), .text(title), .text(price), .text(period),
                     .number(trialDays), .text(perMonth), .bool(owned)])
        }
    }

    /// The three products, in the order the asks are answered.
    package static let products: [Product] = [
        Product(id: "stillwater.pro.yearly", title: "Yearly", price: "$59.99", period: "year",
                trialDays: 7, perMonth: "$5.00", owned: false),
        Product(id: "stillwater.pro.monthly", title: "Monthly", price: "$9.99", period: "month",
                trialDays: 7, perMonth: "$9.99", owned: false),
        Product(id: "stillwater.pro.yearly.offer", title: "Tonight only", price: "$39.99", period: "year",
                trialDays: 7, perMonth: "$3.33", owned: false),
    ]

    private let lock = NSLock()
    /// How many asks of `product` this store has answered.
    private var productAsks = 0

    package init() {}

    /// The order is fixed here, synchronously: each `product` ask takes the
    /// next product under the lock as the edge hands it over, before any
    /// task runs.
    package func perform(_ call: NuxieMachineCall) -> Task<NuxieMachineReply, any Error> {
        let reply: Result<NuxieMachineReply, any Error>
        switch call.externName {
        case "purchase", "restore":
            reply = .success(.purchase(.failed))
        case "product":
            let ask = lock.withLock { () -> Int in
                defer { productAsks += 1 }
                return productAsks
            }
            reply = .success(Self.products[ask % Self.products.count].reply)
        default:
            reply = .failure(NuxieMachineStoreFault.unknownExtern(call.externName))
        }
        return Task { try reply.get() }
    }
}
#endif
