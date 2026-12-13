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
    /// How long a `product` or `has` read waits on the store before failing
    /// with `timeout` (or falling back to the disk cache when available), so a
    /// stuck request never holds a screen waiting forever.
    package static let productReadTimeout: TimeInterval = 5
    /// How long a `purchase` call waits on StoreKit before settling cleanly as
    /// `.pending`, so a wedged sheet or hung pending transaction cannot leave
    /// the machine permanently stuck waiting.
    package static let purchasePendingTimeout: TimeInterval = 60

    private let service: any PrimerStoreService
    private let person: UInt64
    private let publication: PrimerPublication
    private let sleepProvider: any SleepProviderProtocol
    private let cache: PrimerProductDiskCache?
    private let productReadTimeout: TimeInterval
    private let purchaseTimeout: TimeInterval
    private let purchaseFlights: PurchaseFlightTracker

    package init(
        service: any PrimerStoreService,
        person: UInt64,
        publication: PrimerPublication,
        sleepProvider: any SleepProviderProtocol = SystemSleepProvider(),
        cache: PrimerProductDiskCache? = nil,
        productReadTimeout: TimeInterval = PrimerStore.productReadTimeout,
        purchaseTimeout: TimeInterval = PrimerStore.purchasePendingTimeout
    ) {
        self.service = service
        self.person = person
        self.publication = publication
        self.sleepProvider = sleepProvider
        self.cache = cache
        self.productReadTimeout = productReadTimeout
        self.purchaseTimeout = purchaseTimeout
        self.purchaseFlights = PurchaseFlightTracker()
    }

    package func perform(_ call: PrimerMachineCall) -> Task<PrimerMachineReply, any Error> {
        let service = service
        let person = person
        let publication = publication
        let sleepProvider = sleepProvider
        let cache = cache
        let productReadTimeout = productReadTimeout
        let purchaseTimeout = purchaseTimeout
        let purchaseFlights = purchaseFlights
        switch call.externName {
        case "product":
            guard case .text(let id)? = call.arguments.first(where: { $0.name == "ios" })?.value else {
                return Task { .failure(Self.noProduct("no App Store product is named")) }
            }
            return Task {
                await Self.fetchProduct(
                    id: id,
                    from: service,
                    cache: cache,
                    timeout: productReadTimeout,
                    sleepProvider: sleepProvider
                )
            }
        case "has":
            guard let id = Self.extractHasIdentifier(from: call.arguments) else {
                return Task { .failure(Self.noProduct("no entitlement or product is named")) }
            }
            return Task {
                await Self.fetchHas(
                    id: id,
                    from: service,
                    cache: cache,
                    timeout: productReadTimeout,
                    sleepProvider: sleepProvider
                )
            }
        case "purchase":
            guard case .shape(let fields)? = call.arguments.first(where: { $0.name == "product" })?.value,
                  case .text(let id)? = fields.first(where: { $0.name == "id" })?.value else {
                return Task { .failure(Self.noProduct("the purchase names no product")) }
            }
            return Task {
                await Self.performPurchase(
                    id: id,
                    for: person,
                    from: publication,
                    using: service,
                    cache: cache,
                    flights: purchaseFlights,
                    timeout: purchaseTimeout,
                    sleepProvider: sleepProvider
                )
            }
        case "restore":
            return Task {
                let epoch = cache?.currentEpoch()
                let status = await service.restore(for: person)
                if status == .completed {
                    cache?.clearUnownedEntitlements(expectedEpoch: epoch)
                }
                return .purchase(PrimerMachinePurchaseStatus(status))
            }
        default:
            let name = call.externName
            return Task { throw PrimerMachineStoreFault.unknownExtern(name) }
        }
    }

    private static func extractHasIdentifier(from arguments: [PrimerMachineField]) -> String? {
        let preferredNames = ["ios", "entitlement", "product", "id", "name"]
        for key in preferredNames {
            if case .text(let value)? = arguments.first(where: { $0.name == key })?.value, !value.isEmpty {
                return value
            }
        }
        if case .text(let value)? = arguments.first?.value, !value.isEmpty {
            return value
        }
        return nil
    }

    /// Race `service.product(id:)` against `timeout` using unstructured child
    /// tasks so a hung store call that ignores task cancellation cannot hold
    /// back the timeout reply. Falls back to `cache` on offline/timeout when a
    /// disk-cached snapshot exists.
    private static func fetchProduct(
        id: String,
        from service: any PrimerStoreService,
        cache: PrimerProductDiskCache?,
        timeout: TimeInterval,
        sleepProvider: any SleepProviderProtocol
    ) async -> PrimerMachineReply {
        let epoch = cache?.currentEpoch()
        let fallbackReply: @Sendable () -> PrimerMachineReply = {
            if let cached = cache?.product(for: id) {
                return Self.reply(cached)
            }
            return .failure(Self.failure(PrimerStoreFailure.timeout))
        }
        return await raceCall(
            timeout: timeout,
            sleepProvider: sleepProvider,
            timeoutReply: fallbackReply
        ) {
            do {
                if let product = try await service.product(id: id) {
                    cache?.store(product: product, expectedEpoch: epoch)
                    return Self.reply(product)
                } else {
                    return .failure(Self.noProduct("the App Store has no product \(id)"))
                }
            } catch {
                let mapped = Self.failure(error)
                if (mapped.code == .offline || mapped.code == .timeout),
                   let cached = cache?.product(for: id) {
                    return Self.reply(cached)
                }
                return .failure(mapped)
            }
        }
    }

    /// Race `service.has(id:)` against `timeout`, updating `cache` on success
    /// and falling back to `cache` on offline/timeout when available.
    private static func fetchHas(
        id: String,
        from service: any PrimerStoreService,
        cache: PrimerProductDiskCache?,
        timeout: TimeInterval,
        sleepProvider: any SleepProviderProtocol
    ) async -> PrimerMachineReply {
        let epoch = cache?.currentEpoch()
        let fallbackReply: @Sendable () -> PrimerMachineReply = {
            if let cached = cache?.has(entitlement: id) {
                return .answer([.bool(cached)])
            }
            return .failure(Self.failure(PrimerStoreFailure.timeout))
        }
        return await raceCall(
            timeout: timeout,
            sleepProvider: sleepProvider,
            timeoutReply: fallbackReply
        ) {
            do {
                let owned = try await service.has(id: id)
                cache?.store(entitlement: id, owned: owned, expectedEpoch: epoch)
                return .answer([.bool(owned)])
            } catch {
                let mapped = Self.failure(error)
                if (mapped.code == .offline || mapped.code == .timeout),
                   let cached = cache?.has(entitlement: id) {
                    return .answer([.bool(cached)])
                }
                return .failure(mapped)
            }
        }
    }

    /// Race `service.purchase(...)` against `timeout` so a wedged StoreKit
    /// sheet or hung pending transaction settles cleanly with `.pending`.
    /// The underlying StoreKit checkout runs in a detached, deduplicated task
    /// that is NEVER cancelled on timeout or sheet dismissal so StoreKit
    /// verification, transaction finishing, and epoch-guarded cache updates
    /// always run to completion.
    private static func performPurchase(
        id: String,
        for person: UInt64,
        from publication: PrimerPublication,
        using service: any PrimerStoreService,
        cache: PrimerProductDiskCache?,
        flights: PurchaseFlightTracker,
        timeout: TimeInterval,
        sleepProvider: any SleepProviderProtocol
    ) async -> PrimerMachineReply {
        let flight = flights.sharedTask(for: id) {
            let epoch = cache?.currentEpoch()
            let status = await service.purchase(id: id, for: person, from: publication)
            if status == .completed {
                cache?.store(entitlement: id, owned: true, expectedEpoch: epoch)
            }
            return status
        }
        return await raceCall(
            timeout: timeout,
            sleepProvider: sleepProvider,
            cancelWorkOnTimeout: false,
            timeoutReply: { .purchase(.pending) }
        ) {
            let status = await flight.value
            return .purchase(PrimerMachinePurchaseStatus(status))
        }
    }

    /// Tracks in-flight detached StoreKit purchases per product identifier so a
    /// duplicate purchase tap while StoreKit is still running joins the active
    /// checkout rather than overlapping `TransactionService.purchase`.
    private final class PurchaseFlightTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var inFlight: [String: Task<PrimerPurchaseStatus, Never>] = [:]

        func sharedTask(
            for id: String,
            start: @escaping @Sendable () async -> PrimerPurchaseStatus
        ) -> Task<PrimerPurchaseStatus, Never> {
            lock.withLock {
                if let existing = inFlight[id] {
                    return existing
                }
                let task = Task.detached { [weak self] () -> PrimerPurchaseStatus in
                    let status = await start()
                    self?.clear(id: id)
                    return status
                }
                inFlight[id] = task
                return task
            }
        }

        private func clear(id: String) {
            lock.withLock {
                _ = inFlight.removeValue(forKey: id)
            }
        }
    }

    /// Race an unstructured `work` closure against `timeout` via `sleepProvider`.
    /// Whichever finishes first settles the continuation. When
    /// `cancelWorkOnTimeout` is `false` (used by `purchase`), the underlying
    /// work task is left running to completion even if the timer or outer task
    /// settles first.
    private static func raceCall(
        timeout: TimeInterval,
        sleepProvider: any SleepProviderProtocol,
        cancelWorkOnTimeout: Bool = true,
        timeoutReply: @escaping @Sendable () -> PrimerMachineReply,
        work: @escaping @Sendable () async -> PrimerMachineReply
    ) async -> PrimerMachineReply {
        let race = StoreCallRace(cancelReply: timeoutReply, cancelWorkOnSettle: cancelWorkOnTimeout)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.install(continuation) else {
                    continuation.resume(returning: timeoutReply())
                    return
                }
                let fetchTask: Task<Void, Never>
                if cancelWorkOnTimeout {
                    fetchTask = Task {
                        let reply = await work()
                        race.settle(with: reply)
                    }
                } else {
                    fetchTask = Task.detached {
                        let reply = await work()
                        race.settle(with: reply)
                    }
                }
                let timerTask = Task {
                    do {
                        try await sleepProvider.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    race.settle(with: timeoutReply())
                }
                race.attach(fetch: fetchTask, timer: timerTask)
            }
        } onCancel: {
            race.cancel()
        }
    }

    /// Single-shot lock-guarded coordinator for one store call and its
    /// deadline timer.
    private final class StoreCallRace: @unchecked Sendable {
        private let lock = NSLock()
        private let cancelReply: @Sendable () -> PrimerMachineReply
        private let cancelWorkOnSettle: Bool
        private var settled = false
        private var continuation: CheckedContinuation<PrimerMachineReply, Never>?
        private var fetchTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        init(cancelReply: @escaping @Sendable () -> PrimerMachineReply, cancelWorkOnSettle: Bool = true) {
            self.cancelReply = cancelReply
            self.cancelWorkOnSettle = cancelWorkOnSettle
        }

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
                if cancelWorkOnSettle {
                    fetch.cancel()
                }
                timer.cancel()
            }
        }

        /// Delivers `reply` if this is the first finisher and cancels the
        /// competing child task (respecting `cancelWorkOnSettle`). Later calls
        /// are dropped.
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
            if cancelWorkOnSettle {
                taken.1?.cancel()
            }
            taken.2?.cancel()
            taken.0?.resume(returning: reply)
        }

        /// Cancels the timer (and work task when `cancelWorkOnSettle` is true)
        /// and releases any waiting continuation.
        func cancel() {
            settle(with: cancelReply())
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
