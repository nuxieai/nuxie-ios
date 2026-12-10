import Foundation
import StoreKit

enum PurchaseOutcomeSource: String, Equatable, Sendable {
    case checkout
    case transactionStream = "transaction_stream"
    case startupRecovery = "startup_recovery"
    case deferredUpdate = "deferred_update"
    case externalDelegate = "external_delegate"
}

enum PurchaseSyncOutcome: Equatable, Sendable {
    case accepted
    case refused
    case failed
}

enum CurrentEntitlementSyncPurpose: Equatable, Sendable {
    case restore
    case purchase(storeProductId: String)

    func reason(forStoreProductId productId: String) -> SyncPurchaseReason {
        switch self {
        case .restore:
            return .restore
        case .purchase(let storeProductId):
            return storeProductId == productId ? .purchase : .sync
        }
    }
}

struct CurrentEntitlementSyncResult: Equatable, Sendable {
    var granted = 0
    var refused = 0
    var failed = 0

    var isEmpty: Bool { granted + refused + failed == 0 }

    mutating func record(_ outcome: PurchaseSyncOutcome) {
        switch outcome {
        case .accepted: granted += 1
        case .refused: refused += 1
        case .failed: failed += 1
        }
    }
}

struct VerifiedStoreTransaction: Sendable {
    let jwsRepresentation: String
    let transactionId: String
    let originalTransactionId: String
    let productId: String
    let appAccountToken: UUID?
    let isRevoked: Bool
    let finish: (@Sendable () async -> Void)?

    init(
        jwsRepresentation: String,
        transactionId: String,
        originalTransactionId: String,
        productId: String,
        appAccountToken: UUID? = nil,
        isRevoked: Bool = false,
        finish: (@Sendable () async -> Void)? = nil
    ) {
        self.jwsRepresentation = jwsRepresentation
        self.transactionId = transactionId
        self.originalTransactionId = originalTransactionId
        self.productId = productId
        self.appAccountToken = appAccountToken
        self.isRevoked = isRevoked
        self.finish = finish
    }

    init(verification: VerificationResult<Transaction>) throws {
        switch verification {
        case .verified(let transaction):
            self.jwsRepresentation = verification.jwsRepresentation
            self.transactionId = String(transaction.id)
            self.originalTransactionId = String(transaction.originalID)
            self.productId = transaction.productID
            self.appAccountToken = transaction.appAccountToken
            self.isRevoked = transaction.revocationDate != nil
            self.finish = { await transaction.finish() }
        case .unverified(_, let error):
            throw StoreKitError.verificationFailed(error.localizedDescription)
        }
    }
}

/// Abstracts StoreKit 2 entitlement/unfinished enumeration for deterministic unit testing.
protocol StoreTransactionRecoverySources: Sendable {
    func currentEntitlements() async -> [VerifiedStoreTransaction]
    func unfinishedTransactions() async -> [VerifiedStoreTransaction]
}

struct LiveStoreTransactionRecoverySources: StoreTransactionRecoverySources {
    func currentEntitlements() async -> [VerifiedStoreTransaction] {
        var result: [VerifiedStoreTransaction] = []
        for await verification in Transaction.currentEntitlements {
            if let verified = try? VerifiedStoreTransaction(verification: verification) {
                result.append(verified)
            }
        }
        return result
    }

    func unfinishedTransactions() async -> [VerifiedStoreTransaction] {
        var result: [VerifiedStoreTransaction] = []
        for await verification in Transaction.unfinished {
            if let verified = try? VerifiedStoreTransaction(verification: verification) {
                result.append(verified)
            }
        }
        return result
    }
}

/// Observes StoreKit 2 `Transaction.updates`, recovers unfinished/current entitlements on launch,
/// foreground, identify, and reset, persists unsynced JWS receipts in `TransactionEvidenceStore`,
/// submits them through `SyncCoordinator.submitPurchase`, and respects `.full` vs `.observer`
/// transaction finishing ownership.
actor TransactionObserver {
    private let syncCoordinator: SyncCoordinator
    private let identity: IdentityService
    private let settings: PurchaseSettingsProviding
    private let scope: PurchaseStorageScope
    private let evidenceStore: TransactionEvidenceStoreProtocol
    private let ownershipStore: PurchaseAccountOwnershipStoreProtocol
    private let recoverySources: StoreTransactionRecoverySources
    private let dateProvider: DateProviderProtocol
    private let testStoreEnabled: Bool
    private let onReconcilingChanged: @Sendable (Bool) async -> Void

    private var updatesTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var entries: [String: StoredTransactionEvidence] = [:]
    private var ownershipByToken: [UUID: StoredPurchaseAccountOwnership] = [:]
    private var outboxUnavailable = false
    private var isStarted = false

    static func outboxRetryDelay(afterAttempts attempts: Int) -> TimeInterval {
        let clamped = max(1, min(attempts, 10))
        return min(300, pow(2.0, Double(clamped - 1)) * 2.0)
    }

    init(
        syncCoordinator: SyncCoordinator,
        identity: IdentityService,
        settings: PurchaseSettingsProviding,
        scope: PurchaseStorageScope,
        evidenceStore: TransactionEvidenceStoreProtocol,
        ownershipStore: PurchaseAccountOwnershipStoreProtocol,
        recoverySources: StoreTransactionRecoverySources = LiveStoreTransactionRecoverySources(),
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        testStoreEnabled: Bool = false,
        onReconcilingChanged: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) {
        self.syncCoordinator = syncCoordinator
        self.identity = identity
        self.settings = settings
        self.scope = scope
        self.evidenceStore = evidenceStore
        self.ownershipStore = ownershipStore
        self.recoverySources = recoverySources
        self.dateProvider = dateProvider
        self.testStoreEnabled = testStoreEnabled
        self.onReconcilingChanged = onReconcilingChanged
    }

    deinit {
        updatesTask?.cancel()
        retryTask?.cancel()
    }

    // MARK: - Lifecycle

    func start(runInitialRecovery: Bool = true) async {
        guard !isStarted else { return }
        isStarted = true
        loadDurableState()
        await notifyReconcilingState()

        guard !testStoreEnabled else { return }

        updatesTask = Task { [weak self] in
            for await verification in Transaction.updates {
                guard !Task.isCancelled else { break }
                if let verified = try? VerifiedStoreTransaction(verification: verification) {
                    await self?.processVerifiedTransaction(
                        verified,
                        reason: .sync,
                        requesterDistinctId: nil,
                        commercialContext: nil
                    )
                }
            }
        }

        if runInitialRecovery {
            await recoverAndFlush()
        }
    }

    func stop() {
        isStarted = false
        updatesTask?.cancel()
        updatesTask = nil
        retryTask?.cancel()
        retryTask = nil
    }

    func outboxCannotSave() {
        outboxUnavailable = true
    }

    // MARK: - Submission & Recovery

    /// Processes a StoreKit 2 verified transaction (from checkout, restore, updates, or recovery),
    /// durably persists it before submission, submits via `SyncCoordinator.submitPurchase`, and
    /// finishes the transaction only when `purchaseHandlingMode == .full`.
    @discardableResult
    func processVerifiedTransaction(
        _ transaction: VerifiedStoreTransaction,
        reason: SyncPurchaseReason,
        requesterDistinctId: String?,
        commercialContext: PurchaseCommercialContext?
    ) async -> PurchaseSyncOutcome {
        let distinctId = requesterDistinctId ?? identity.getDistinctId()
        let now = dateProvider.now()
        let finishRequired = settings.purchaseHandlingMode() == .full

        // If another customer already owns this appAccountToken locally and this is a passive
        // `.sync`, do not bounce ownership away from them.
        if reason == .sync,
           let token = transaction.appAccountToken,
           let owner = ownershipByToken[token],
           owner.distinctId != distinctId,
           !transaction.isRevoked
        {
            return .refused
        }

        let incoming = StoredTransactionEvidence(
            scope: scope,
            transactionJws: transaction.jwsRepresentation,
            transactionId: transaction.transactionId,
            originalTransactionId: transaction.originalTransactionId,
            productId: transaction.productId,
            distinctId: distinctId,
            recordedAt: now,
            isRevoked: transaction.isRevoked,
            finishRequired: finishRequired,
            commercialContext: commercialContext,
            appAccountToken: transaction.appAccountToken,
            reason: reason,
            storeKitEnvironment: storeKitEnvironment(ofSignedTransaction: transaction.jwsRepresentation)
        )

        let existing = entries[transaction.transactionId]
        if let existing, existing.isNewerThanStoreRead(revoked: transaction.isRevoked) {
            return existing.answeredAt != nil ? .accepted : .failed
        }
        if let existing,
           existing.answeredAt != nil,
           existing.distinctId == distinctId,
           reason == .sync,
           !existing.finishRequired
        {
            return .accepted
        }

        let admitted = incoming.admitted(over: existing)
        entries[transaction.transactionId] = admitted
        saveEvidence()
        await notifyReconcilingState()

        let outcome = await submitAdmittedEntry(admitted, finish: transaction.finish)
        scheduleRetryIfNeeded()
        return outcome
    }

    /// Scans `Transaction.unfinished` and `Transaction.currentEntitlements` and flushes any unsynced outbox items.
    func recoverAndFlush() async {
        guard !testStoreEnabled else { return }
        let currentDistinctId = identity.getDistinctId()
        await flushPendingPurchases()

        let unfinished = await recoverySources.unfinishedTransactions()
        for tx in unfinished {
            guard !Task.isCancelled else { return }
            _ = await processVerifiedTransaction(
                tx,
                reason: .sync,
                requesterDistinctId: currentDistinctId,
                commercialContext: nil
            )
        }

        let current = await recoverySources.currentEntitlements()
        for tx in current {
            guard !Task.isCancelled else { return }
            _ = await processVerifiedTransaction(
                tx,
                reason: .sync,
                requesterDistinctId: currentDistinctId,
                commercialContext: nil
            )
        }
    }

    /// Explicit entitlement scan for `restore()` or already-owned checkout claims.
    func syncCurrentEntitlements(
        purpose: CurrentEntitlementSyncPurpose,
        for distinctId: String
    ) async -> CurrentEntitlementSyncResult {
        guard !testStoreEnabled else { return CurrentEntitlementSyncResult() }
        var result = CurrentEntitlementSyncResult()
        let entitlements = await recoverySources.currentEntitlements()
        for tx in entitlements {
            guard !Task.isCancelled else { break }
            let reason = purpose.reason(forStoreProductId: tx.productId)
            let outcome = await processVerifiedTransaction(
                tx,
                reason: reason,
                requesterDistinctId: distinctId,
                commercialContext: nil
            )
            if reason != .sync {
                result.record(outcome)
            }
        }
        return result
    }

    /// Retries all unsynced outbox entries for the active customer immediately (e.g. before `spendFeature` or on foreground).
    func flushPendingPurchases() async {
        guard !testStoreEnabled else { return }
        let currentDistinctId = identity.getDistinctId()
        let pending = entries.values
            .filter { $0.isUnsent && $0.distinctId == currentDistinctId }
            .sorted { $0.recordedAt < $1.recordedAt }

        for entry in pending {
            guard !Task.isCancelled else { break }
            _ = await submitAdmittedEntry(entry, finish: nil)
        }
        await notifyReconcilingState()
        scheduleRetryIfNeeded()
    }

    /// Returns whether the active customer currently has unsynced StoreKit purchases awaiting `POST /v1/purchase`.
    func hasPendingUnsyncedPurchases(for distinctId: String? = nil) -> Bool {
        let target = distinctId ?? identity.getDistinctId()
        return entries.values.contains { $0.isUnsent && $0.distinctId == target && !$0.isRevoked }
    }

    func handleIdentityChanged() async {
        await notifyReconcilingState()
        if isStarted && !testStoreEnabled {
            await recoverAndFlush()
        }
    }

    // MARK: - Private Submission & Persistence

    private func submitAdmittedEntry(
        _ entry: StoredTransactionEvidence,
        finish: (@Sendable () async -> Void)?
    ) async -> PurchaseSyncOutcome {
        guard entry.isUnsent else {
            if entry.finishRequired, settings.purchaseHandlingMode() == .full, let finish {
                await finish()
                markFinished(transactionId: entry.transactionId)
            }
            return .accepted
        }

        // Only submit while the entry's requester is still the active customer on this install.
        guard identity.getDistinctId() == entry.distinctId else {
            return .failed
        }

        do {
            _ = try await syncCoordinator.submitPurchase(
                transactionJwt: entry.transactionJws,
                reason: entry.reason
            )
            guard entries[entry.transactionId]?.admissionId == entry.admissionId else {
                return .accepted
            }
            let now = dateProvider.now()
            entries[entry.transactionId] = entry.replacing(answeredAt: now)
            if let token = entry.appAccountToken {
                var authorities = ownershipByToken[token]?.productAuthorities ?? [:]
                authorities[entry.productId] = .nativeStoreKit
                let record = StoredPurchaseAccountOwnership(
                    scope: scope,
                    appAccountToken: token,
                    distinctId: entry.distinctId,
                    productAuthorities: authorities
                )
                ownershipByToken[token] = record
                _ = ownershipStore.upsert(record)
            }
            saveEvidence()

            if settings.purchaseHandlingMode() == .full, let finish {
                await finish()
                markFinished(transactionId: entry.transactionId)
            }
            await notifyReconcilingState()
            return .accepted
        } catch let error as NuxieSyncApiError {
            guard entries[entry.transactionId]?.admissionId == entry.admissionId else {
                return .failed
            }
            switch error {
            case .badRequest, .conflict:
                // Terminal refusal for this customer (e.g., 409 owned by another account on passive sync, or 400 invalid proof).
                entries[entry.transactionId] = entry.replacing(answeredAt: dateProvider.now())
                saveEvidence()
                await notifyReconcilingState()
                return .refused
            default:
                entries[entry.transactionId] = entry.replacingAfterFailedSend(at: dateProvider.now())
                saveEvidence()
                await notifyReconcilingState()
                return .failed
            }
        } catch {
            if entries[entry.transactionId]?.admissionId == entry.admissionId {
                entries[entry.transactionId] = entry.replacingAfterFailedSend(at: dateProvider.now())
                saveEvidence()
            }
            await notifyReconcilingState()
            return .failed
        }
    }

    private func markFinished(transactionId: String) {
        guard let current = entries[transactionId] else { return }
        let updated = StoredTransactionEvidence(
            scope: current.scope,
            transactionJws: current.transactionJws,
            transactionId: current.transactionId,
            originalTransactionId: current.originalTransactionId,
            productId: current.productId,
            distinctId: current.distinctId,
            recordedAt: current.recordedAt,
            productFeatureIds: current.productFeatureIds,
            isRevoked: current.isRevoked,
            finishRequired: false,
            commercialContext: current.commercialContext,
            checkoutCompletionEventId: current.checkoutCompletionEventId,
            completionDeliveredAt: current.completionDeliveredAt,
            answeredAt: current.answeredAt,
            appAccountToken: current.appAccountToken,
            reason: current.reason,
            storeKitEnvironment: current.storeKitEnvironment,
            sendAttempts: current.sendAttempts,
            retryDueAt: current.retryDueAt,
            admissionId: current.admissionId
        )
        entries[transactionId] = updated
        saveEvidence()
    }

    private func scheduleRetryIfNeeded() {
        retryTask?.cancel()
        retryTask = nil
        guard isStarted, !testStoreEnabled else { return }

        let currentDistinctId = identity.getDistinctId()
        let nextDue = entries.values
            .filter { $0.isUnsent && $0.distinctId == currentDistinctId }
            .compactMap(\.retryDueAt)
            .min()

        guard let nextDue else { return }
        let delay = max(0.25, nextDue.timeIntervalSince(dateProvider.now()))
        retryTask = Task { [weak self] in
            let nanos = UInt64(min(delay, 300) * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flushPendingPurchases()
        }
    }

    private func notifyReconcilingState() async {
        await onReconcilingChanged(hasPendingUnsyncedPurchases())
    }

    private func loadDurableState() {
        switch evidenceStore.load() {
        case .value(let loaded):
            entries = loaded.filter { $0.value.scope == scope }
        case .absent:
            entries = [:]
        case .unreadable:
            outboxUnavailable = true
            entries = [:]
        }

        switch ownershipStore.load() {
        case .value(let loaded):
            var mapped: [UUID: StoredPurchaseAccountOwnership] = [:]
            for record in loaded.values where record.scope == scope {
                mapped[record.appAccountToken] = record
            }
            ownershipByToken = mapped
        case .absent, .unreadable:
            ownershipByToken = [:]
        }
    }

    private func saveEvidence() {
        guard !outboxUnavailable else { return }
        if !evidenceStore.save(entries) {
            outboxUnavailable = true
        }
    }
}
