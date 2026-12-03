#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie

/// The store a Nux Experience's `nuxie/store` calls reach: `product`,
/// `purchase` and `restore`, each answered through the app's store
/// ([`NuxStoreService`]) by what its arguments name.
///
/// - `product(ios:, android:)` answers the App Store product its `ios`
///   argument names, as a `Product`; a product the store does not have, or
///   no `ios` argument, is the failure `refused`.
/// - `purchase(product:)` buys the product whose `id` the `Product` it is
///   handed holds, and answers a `Purchase` with the store's status.
/// - `restore()` answers a `Purchase` with the restore's status.
///
/// A purchase or restore is for `person`, the person its record runs for:
/// the store refuses one that begins once she is no longer here. A purchase
/// is offered by `publication`, the version its record runs.
///
/// Any other extern is a fault ([`NuxieMachineStoreFault.unknownExtern`]).
package struct NuxStore: NuxieMachineStore {
    private let service: any NuxStoreService
    private let person: UInt64
    private let publication: NuxPublication

    package init(service: any NuxStoreService, person: UInt64, publication: NuxPublication) {
        self.service = service
        self.person = person
        self.publication = publication
    }

    package func perform(_ call: NuxieMachineCall) -> Task<NuxieMachineReply, any Error> {
        let service = service
        let person = person
        let publication = publication
        switch call.externName {
        case "product":
            guard case .text(let id)? = call.arguments.first(where: { $0.name == "ios" })?.value else {
                return Task { .failure(Self.noProduct("no App Store product is named")) }
            }
            return Task {
                do {
                    guard let product = try await service.product(id: id) else {
                        return .failure(Self.noProduct("the App Store has no product \(id)"))
                    }
                    return Self.reply(product)
                } catch {
                    return .failure(Self.failure(error))
                }
            }
        case "purchase":
            guard case .shape(let fields)? = call.arguments.first(where: { $0.name == "product" })?.value,
                  case .text(let id)? = fields.first(where: { $0.name == "id" })?.value else {
                return Task { .failure(Self.noProduct("the purchase names no product")) }
            }
            return Task {
                .purchase(NuxieMachinePurchaseStatus(await service.purchase(id: id, for: person, from: publication)))
            }
        case "restore":
            return Task { .purchase(NuxieMachinePurchaseStatus(await service.restore(for: person))) }
        default:
            let name = call.externName
            return Task { throw NuxieMachineStoreFault.unknownExtern(name) }
        }
    }

    /// `product` as `nuxie/store`'s `Product`: `id`, `title`, `price`,
    /// `period`, `trial_days`, `per_month`, `owned`, in that order, an
    /// optional with nothing in it as none.
    static func reply(_ product: NuxStoreProduct) -> NuxieMachineReply {
        .answer([
            .text(product.id), .text(product.title), .text(product.price), .text(product.period),
            product.trialDays.map(NuxieMachineValue.number) ?? .nothing,
            product.perMonth.map(NuxieMachineValue.text) ?? .nothing,
            .bool(product.owned),
        ])
    }

    private static func noProduct(_ message: String) -> NuxieMachineFailure {
        NuxieMachineFailure(code: .refused, reason: "no-product", message: message)
    }

    /// The store's failure ([`NuxStoreFailure`]) as the machine's: `offline`,
    /// `timeout`, and anything else `error`.
    private static func failure(_ error: Error) -> NuxieMachineFailure {
        switch error as? NuxStoreFailure {
        case .offline?:
            return NuxieMachineFailure(code: .offline, reason: "offline", message: "You're offline.")
        case .timeout?:
            return NuxieMachineFailure(code: .timeout, reason: "timeout", message: "The store did not answer in time.")
        case .other(let described)?:
            return NuxieMachineFailure(code: .error, reason: "store", message: described)
        case nil:
            return NuxieMachineFailure(code: .error, reason: "store", message: "\(error)")
        }
    }
}

extension NuxieMachinePurchaseStatus {
    init(_ status: NuxPurchaseStatus) {
        switch status {
        case .completed: self = .completed
        case .cancelled: self = .cancelled
        case .failed: self = .failed
        case .pending: self = .pending
        }
    }
}
#endif
