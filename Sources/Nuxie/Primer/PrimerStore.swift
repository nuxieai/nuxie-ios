#if PRIMER_MACHINE_ENABLED && canImport(PrimerMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || PRIMER_MACHINE_SIM_X86_64)
import Foundation
import PrimerMachine

/// The store a Nux Experience's `nuxie/store` calls reach: `product`,
/// `purchase` and `restore`, each answered through the app's store
/// ([`PrimerStoreService`]) by what its arguments name.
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
/// Any other extern is a fault ([`PrimerMachineStoreFault.unknownExtern`]).
package struct PrimerStore: PrimerMachineStore {
    /// How long a `product` read waits on the store before failing with
    /// `timeout`, so a stuck product request never holds a screen waiting
    /// on `not pending(product)` forever. Purchases and restores carry no
    /// timeout here.
    package static let productReadTimeout: TimeInterval = 5

    private let service: any PrimerStoreService
    private let person: UInt64
    private let publication: PrimerPublication
    private let sleepProvider: any SleepProviderProtocol

    package init(service: any PrimerStoreService, person: UInt64, publication: PrimerPublication,
                 sleepProvider: any SleepProviderProtocol = SystemSleepProvider()) {
        self.service = service
        self.person = person
        self.publication = publication
        self.sleepProvider = sleepProvider
    }

    package func perform(_ call: PrimerMachineCall) -> Task<PrimerMachineReply, any Error> {
        let service = service
        let person = person
        let publication = publication
        let sleepProvider = sleepProvider
        switch call.externName {
        case "product":
            guard case .text(let id)? = call.arguments.first(where: { $0.name == "ios" })?.value else {
                return Task { .failure(Self.noProduct("no App Store product is named")) }
            }
            return Task {
                await Self.fetchProduct(id: id, from: service, sleepProvider: sleepProvider)
            }
        case "purchase":
            guard case .shape(let fields)? = call.arguments.first(where: { $0.name == "product" })?.value,
                  case .text(let id)? = fields.first(where: { $0.name == "id" })?.value else {
                return Task { .failure(Self.noProduct("the purchase names no product")) }
            }
            return Task {
                .purchase(PrimerMachinePurchaseStatus(await service.purchase(id: id, for: person, from: publication)))
            }
        case "restore":
            return Task { .purchase(PrimerMachinePurchaseStatus(await service.restore(for: person))) }
        default:
            let name = call.externName
            return Task { throw PrimerMachineStoreFault.unknownExtern(name) }
        }
    }

    /// Race `service.product(id:)` against [`productReadTimeout`] using
    /// unstructured child tasks so a hung store call that ignores task
    /// cancellation cannot hold back the timeout reply. Whichever finishes
    /// first settles the reply and cancels the other; any late reply or
    /// timer completion after settlement is dropped.
    private static func fetchProduct(
        id: String,
        from service: any PrimerStoreService,
        sleepProvider: any SleepProviderProtocol
    ) async -> PrimerMachineReply {
        let race = ProductReadRace()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.install(continuation) else {
                    continuation.resume(returning: .failure(Self.failure(PrimerStoreFailure.timeout)))
                    return
                }
                let fetchTask = Task {
                    let reply: PrimerMachineReply
                    do {
                        if let product = try await service.product(id: id) {
                            reply = Self.reply(product)
                        } else {
                            reply = .failure(Self.noProduct("the App Store has no product \(id)"))
                        }
                    } catch {
                        reply = .failure(Self.failure(error))
                    }
                    race.settle(with: reply)
                }
                let timerTask = Task {
                    do {
                        try await sleepProvider.sleep(for: Self.productReadTimeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    race.settle(with: .failure(Self.failure(PrimerStoreFailure.timeout)))
                }
                race.attach(fetch: fetchTask, timer: timerTask)
            }
        } onCancel: {
            race.cancel()
        }
    }

    /// Single-shot lock-guarded coordinator for one product read and its
    /// deadline timer.
    private final class ProductReadRace: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private var continuation: CheckedContinuation<PrimerMachineReply, Never>?
        private var fetchTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        /// Installs `continuation` if the race has not already been canceled.
        /// Returns `false` when already settled so the caller resumes at once
        /// without launching child work.
        func install(_ continuation: CheckedContinuation<PrimerMachineReply, Never>) -> Bool {
            lock.withLock {
                if settled { return false }
                self.continuation = continuation
                return true
            }
        }

        /// Stores the child tasks, or cancels them immediately if the race
        /// already settled before attachment.
        func attach(fetch: Task<Void, Never>, timer: Task<Void, Never>) {
            let cancelNow = lock.withLock { () -> Bool in
                if settled { return true }
                fetchTask = fetch
                timerTask = timer
                return false
            }
            if cancelNow {
                fetch.cancel()
                timer.cancel()
            }
        }

        /// Delivers `reply` if this is the first finisher and cancels the
        /// competing child task. Later calls are dropped.
        func settle(with reply: PrimerMachineReply) {
            let taken = lock.withLock { () -> (CheckedContinuation<PrimerMachineReply, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard !settled else { return (nil, nil, nil) }
                settled = true
                defer {
                    continuation = nil
                    fetchTask = nil
                    timerTask = nil
                }
                return (continuation, fetchTask, timerTask)
            }
            taken.1?.cancel()
            taken.2?.cancel()
            taken.0?.resume(returning: reply)
        }

        /// Cancels both child tasks and releases any waiting continuation.
        func cancel() {
            settle(with: .failure(PrimerStore.failure(PrimerStoreFailure.timeout)))
        }
    }

    /// The twelve fields of `nuxie/store`'s `Product` shape, in the exact
    /// order `library/nuxie/store.nux` declares them. Both `PrimerStore` and
    /// `PrimerMachineStandInStore` encode a product through this one table so
    /// the two cannot drift.
    package enum ProductField: String, CaseIterable, Sendable {
        case id
        case title
        case price
        case period
        case perMonth = "per_month"
        case owned
        case offer
        case offerPrice = "offer_price"
        case offerPeriod = "offer_period"
        case offerUnits = "offer_units"
        case offerPeriods = "offer_periods"
        case offerEligible = "offer_eligible"

        func value(from product: PrimerStoreProduct) -> PrimerMachineValue {
            switch self {
            case .id: return .text(product.id)
            case .title: return .text(product.title)
            case .price: return .text(product.price)
            case .period: return .text(product.period)
            case .perMonth: return product.perMonth.map(PrimerMachineValue.text) ?? .nothing
            case .owned: return .bool(product.owned)
            case .offer: return product.offer.map { .enumeration($0.kind.rawValue) } ?? .nothing
            case .offerPrice: return product.offer?.price.map(PrimerMachineValue.text) ?? .nothing
            case .offerPeriod: return product.offer?.period.map(PrimerMachineValue.text) ?? .nothing
            case .offerUnits: return product.offer?.units.map(PrimerMachineValue.number) ?? .nothing
            case .offerPeriods: return product.offer?.periods.map(PrimerMachineValue.number) ?? .nothing
            case .offerEligible: return product.offer.map { .bool($0.eligible) } ?? .nothing
            }
        }
    }

    /// `product` as `nuxie/store`'s twelve-field `Product` shape, in
    /// [`ProductField`] order.
    package static func reply(_ product: PrimerStoreProduct) -> PrimerMachineReply {
        .answer(ProductField.allCases.map { $0.value(from: product) })
    }

    private static func noProduct(_ message: String) -> PrimerMachineFailure {
        PrimerMachineFailure(code: .refused, reason: "no-product", message: message)
    }

    /// The store's failure ([`PrimerStoreFailure`]) as the machine's: `offline`,
    /// `timeout`, and anything else `error`.
    private static func failure(_ error: Error) -> PrimerMachineFailure {
        switch error as? PrimerStoreFailure {
        case .offline?:
            return PrimerMachineFailure(code: .offline, reason: "offline", message: "You're offline.")
        case .timeout?:
            return PrimerMachineFailure(code: .timeout, reason: "timeout", message: "The store did not answer in time.")
        case .other(let described)?:
            return PrimerMachineFailure(code: .error, reason: "store", message: described)
        case nil:
            return PrimerMachineFailure(code: .error, reason: "store", message: "\(error)")
        }
    }
}

extension PrimerMachinePurchaseStatus {
    init(_ status: PrimerPurchaseStatus) {
        switch status {
        case .completed: self = .completed
        case .cancelled: self = .cancelled
        case .failed: self = .failed
        case .pending: self = .pending
        }
    }
}
#endif
