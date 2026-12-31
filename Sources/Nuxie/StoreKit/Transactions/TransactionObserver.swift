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
    case passiveSync

    func reason(forStoreProductId productId: String) -> SyncPurchaseReason {
        switch self {
        case .restore:
            return .restore
        case .purchase(let storeProductId):
            return storeProductId == productId ? .purchase : .sync
        case .passiveSync:
            return .sync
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
    private let pendingPurchaseStore: PendingPurchaseStoreProtocol?
    private let eventSink: SystemEventSink?
    private let recoverySources: StoreTransactionRecoverySources
    private let dateProvider: DateProviderProtocol
    private let testStoreEnabled: Bool
    private let previewSessionActive: Bool
    private let onReconcilingChanged: @Sendable (Bool) async -> Void

    private static let checkoutRecoveryTTL: TimeInterval = 15 * 60
    private static let pendingRecoveryTTL: TimeInterval = 30 * 24 * 60 * 60

    private var updatesTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var passiveSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var entries: [String: StoredTransactionEvidence] = [:]
    private var ownershipByToken: [UUID: StoredPurchaseAccountOwnership] = [:]
    private var pendingFinishHandlers: [String: @Sendable () async -> Void] = [:]
    private var inFlightSubmissions: [UUID: Task<PurchaseSyncOutcome, Never>] = [:]
    private var outboxUnavailable = false
    private var isStarted = false
    private var lifecycleGeneration: UInt64 = 0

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
        pendingPurchaseStore: PendingPurchaseStoreProtocol? = nil,
        eventSink: SystemEventSink? = nil,
        recoverySources: StoreTransactionRecoverySources = LiveStoreTransactionRecoverySources(),
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        testStoreEnabled: Bool = false,
        previewSessionActive: Bool = false,
        onReconcilingChanged: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) {
        self.syncCoordinator = syncCoordinator
        self.identity = identity
        self.settings = settings
        self.scope = scope
        self.evidenceStore = evidenceStore
        self.ownershipStore = ownershipStore
        self.pendingPurchaseStore = pendingPurchaseStore
        self.eventSink = eventSink
        self.recoverySources = recoverySources
        self.dateProvider = dateProvider
        self.testStoreEnabled = testStoreEnabled
        self.previewSessionActive = previewSessionActive
        self.onReconcilingChanged = onReconcilingChanged
    }

    deinit {
        updatesTask?.cancel()
        retryTask?.cancel()
        for task in passiveSyncTasks.values {
            task.cancel()
        }
    }

    /// Native StoreKit checkout (`.full` without a host delegate) always observes `Transaction.updates`
    /// and unfinished/current entitlements so Nuxie can recover and finish purchases durably.
    /// In `.observer` mode or when a host `purchaseDelegate` owns checkout, passive observation is
    /// governed by `settings.passiveStoreSync()`.
    private var shouldObserveStorePassively: Bool {
        if settings.purchaseHandlingMode() == .full && settings.purchaseDelegate() == nil {
            return true
        }
        return settings.passiveStoreSync()
    }

    /// Strict non-interference invariant: never call `Transaction.finish()` in `.observer` mode
    /// or when a host `purchaseDelegate` owns StoreKit checkout.
    private var shouldFinishTransactions: Bool {
        settings.purchaseHandlingMode() == .full && settings.purchaseDelegate() == nil
    }

    /// Pending native Ask-to-Buy / post-crash bindings apply whenever Nuxie ran native StoreKit
    /// checkout (both `.full` and `.observer` without a host delegate), never for delegate checkouts.
    private var shouldMatchPendingNativeBinding: Bool {
        settings.purchaseDelegate() == nil
    }

    private func cancelPassiveSyncTasks() {
        for task in passiveSyncTasks.values {
            task.cancel()
        }
        passiveSyncTasks.removeAll()
    }

    @discardableResult
    private func startUpdatesLoopIfNeeded() -> Bool {
        guard updatesTask == nil else { return false }
        updatesTask = Task { [weak self] in
            for await verification in Transaction.updates {
                guard !Task.isCancelled else { break }
                if let verified = try? VerifiedStoreTransaction(verification: verification) {
                    await self?.handlePassiveStoreUpdate(verified)
                }
            }
        }
        return true
    }

    private func handlePassiveStoreUpdate(_ verified: VerifiedStoreTransaction) async {
        guard shouldObserveStorePassively else { return }
        _ = await processVerifiedTransaction(
            verified,
            reason: .sync,
            requesterDistinctId: nil,
            commercialContext: nil,
            readOnlyPassive: settings.purchaseDelegate() != nil
        )
    }

    // MARK: - Lifecycle

    func start(runInitialRecovery: Bool = true) async {
        guard !isStarted else { return }
        isStarted = true
        loadDurableState()
        await notifyReconcilingState()

        guard !testStoreEnabled, !previewSessionActive else { return }

        if shouldObserveStorePassively {
            startUpdatesLoopIfNeeded()
        }

        if runInitialRecovery {
            await recoverAndFlush()
        }
    }

    func handlePurchaseSettingsChanged(runRecovery: Bool = true) async {
        guard isStarted, !testStoreEnabled, !previewSessionActive else { return }
        if shouldObserveStorePassively {
            let startedNow = startUpdatesLoopIfNeeded()
            if startedNow && runRecovery {
                scheduleTrackedRecovery()
            }
        } else {
            updatesTask?.cancel()
            updatesTask = nil
            cancelPassiveSyncTasks()
        }
    }

    private func scheduleTrackedRecovery() {
        let taskId = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.recoverAndFlush()
            await self.clearPassiveSyncTask(taskId)
        }
        passiveSyncTasks[taskId] = task
    }

    /// Schedules an orthogonal, non-blocking, strictly read-only passive entitlement scan after
    /// external delegate purchase/restore so delegate checkout returns and advances journeys
    /// immediately without waiting on StoreKit enumeration or `/v1/purchase` network I/O.
    func schedulePassiveEntitlementSync(for distinctId: String) {
        guard !testStoreEnabled, !previewSessionActive else { return }
        guard shouldObserveStorePassively else { return }
        let taskId = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            _ = await self.syncCurrentEntitlements(purpose: .passiveSync, for: distinctId)
            await self.clearPassiveSyncTask(taskId)
        }
        passiveSyncTasks[taskId] = task
    }

    private func clearPassiveSyncTask(_ taskId: UUID) {
        passiveSyncTasks.removeValue(forKey: taskId)
    }

    /// Awaits any in-flight background passive entitlement scans (used by deterministic unit tests).
    func awaitPendingPassiveSyncs() async {
        while let task = passiveSyncTasks.values.first {
            await task.value
        }
    }

    func stop() {
        isStarted = false
        lifecycleGeneration &+= 1
        updatesTask?.cancel()
        updatesTask = nil
        retryTask?.cancel()
        retryTask = nil
        cancelPassiveSyncTasks()
        for task in inFlightSubmissions.values {
            task.cancel()
        }
        inFlightSubmissions.removeAll()
        pendingFinishHandlers.removeAll()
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
        commercialContext: PurchaseCommercialContext?,
        readOnlyPassive: Bool = false,
        readOnlyFinish: Bool = false
    ) async -> PurchaseSyncOutcome {
        let now = dateProvider.now()
        let allowFinish = !readOnlyPassive && !readOnlyFinish && shouldFinishTransactions
        let finishRequired = allowFinish
        if let finish = transaction.finish, allowFinish {
            pendingFinishHandlers[transaction.transactionId] = finish
        }

        // Recover deferred Ask-to-Buy / post-crash checkout binding when a passive `.sync` arrives.
        var effectiveReason = reason
        var effectiveDistinctId = requesterDistinctId ?? identity.getDistinctId()
        var effectiveContext = commercialContext
        var matchedPendingKey: String?
        if reason == .sync, !transaction.isRevoked, !readOnlyPassive, shouldMatchPendingNativeBinding,
           let matched = matchPendingCheckoutBinding(for: transaction, now: now)
        {
            effectiveReason = .purchase
            effectiveDistinctId = matched.record.distinctId
            effectiveContext = matched.record.commercialContext
            matchedPendingKey = matched.key
        }

        // If another customer already owns this appAccountToken locally and this is a passive
        // `.sync`, do not bounce ownership away from them.
        if effectiveReason == .sync,
           let token = transaction.appAccountToken,
           let owner = ownershipByToken[token],
           owner.distinctId != effectiveDistinctId,
           !transaction.isRevoked
        {
            return .refused
        }

        let existing = entries[transaction.transactionId]
        if let existing, existing.isNewerThanStoreRead(revoked: transaction.isRevoked) {
            return existing.answeredAt != nil ? .accepted : .failed
        }

        // Preserve an unsent explicit purchase/restore claim when passive `.sync` recovery
        // sees the same transaction (unless superseded by a revocation or another explicit claim).
        if let existing,
           existing.isUnsent,
           effectiveReason == .sync,
           !transaction.isRevoked,
           (existing.reason == .purchase || existing.reason == .restore)
        {
            let outcome = await submitAdmittedEntry(
                existing,
                finish: allowFinish ? transaction.finish : nil,
                persistedInitial: !outboxUnavailable,
                allowFinish: allowFinish
            )
            scheduleRetryIfNeeded()
            return outcome
        }

        // If already answered for this customer with the same revocation state on passive `.sync`:
        // finish without re-submitting ONLY if accepted (`finishRequired` stays false on terminal refusals).
        if let existing,
           existing.answeredAt != nil,
           existing.distinctId == effectiveDistinctId,
           existing.isRevoked == transaction.isRevoked,
           effectiveReason == .sync
        {
            if existing.finishRequired,
               allowFinish,
               !outboxUnavailable,
               let finish = transaction.finish ?? pendingFinishHandlers[transaction.transactionId]
            {
                await finish()
                pendingFinishHandlers.removeValue(forKey: transaction.transactionId)
                markFinished(transactionId: transaction.transactionId)
            }
            return .accepted
        }

        let incoming = StoredTransactionEvidence(
            scope: scope,
            transactionJws: transaction.jwsRepresentation,
            transactionId: transaction.transactionId,
            originalTransactionId: transaction.originalTransactionId,
            productId: transaction.productId,
            distinctId: effectiveDistinctId,
            recordedAt: now,
            isRevoked: transaction.isRevoked,
            finishRequired: finishRequired,
            commercialContext: effectiveContext,
            appAccountToken: transaction.appAccountToken,
            reason: effectiveReason,
            storeKitEnvironment: storeKitEnvironment(ofSignedTransaction: transaction.jwsRepresentation)
        )

        // When a previously settled transaction becomes revoked, admit it as a brand-new submission
        // rather than reusing the prior answered state.
        let isNewRevocation = (existing?.answeredAt != nil) && transaction.isRevoked && !(existing?.isRevoked ?? false)
        var admitted = isNewRevocation ? incoming : incoming.admitted(over: existing)
        let shouldEmitCompletion = !transaction.isRevoked
            && effectiveContext != nil
            && admitted.completionDeliveredAt == nil
            && (matchedPendingKey != nil || reason == .purchase)
        if shouldEmitCompletion {
            admitted = markCompletionDelivered(admitted, at: now)
        }
        entries[transaction.transactionId] = admitted
        let persistedInitial = saveEvidence()
        if let matchedPendingKey {
            consumePendingCheckoutBinding(forKey: matchedPendingKey)
        }
        if shouldEmitCompletion, let ctx = effectiveContext {
            let source: PurchaseOutcomeSource = matchedPendingKey != nil ? .deferredUpdate : .checkout
            let storeEnv = purchaseCompletionStoreEnvironment(
                storeKitEnvironment: storeKitEnvironment(ofSignedTransaction: transaction.jwsRepresentation),
                scope: scope
            )
            var props: [String: Any] = [
                "store_product_id": ctx.storeProductId,
                "source": source.rawValue,
                "test_store": false,
                "transaction_id": transaction.transactionId,
            ]
            if !ctx.experienceId.isEmpty { props["experience_id"] = ctx.experienceId }
            if !ctx.experienceVersionId.isEmpty { props["experience_version_id"] = ctx.experienceVersionId }
            if let dp = ctx.displayPrice { props["display_price"] = dp }
            if let price = ctx.price { props["price"] = price }
            if let storeEnv { props["store_environment"] = storeEnv }
            eventSink?.emit(
                SystemEventNames.purchaseCompleted,
                properties: props,
                distinctId: effectiveDistinctId
            )
        }
        await notifyReconcilingState()

        let outcome = await submitAdmittedEntry(
            admitted,
            finish: allowFinish ? transaction.finish : nil,
            persistedInitial: persistedInitial,
            allowFinish: allowFinish
        )
        scheduleRetryIfNeeded()
        return outcome
    }

    /// Scans `Transaction.unfinished` and `Transaction.currentEntitlements` and flushes any unsynced outbox items.
    func recoverAndFlush() async {
        guard !testStoreEnabled, !previewSessionActive else { return }
        let generation = lifecycleGeneration
        let currentDistinctId = identity.getDistinctId()
        // Capture initial delegate / finishing restrictions BEFORE the first suspension so a
        // concurrent switch to `.full` during outbox flush or StoreKit enumeration cannot
        // retroactively authorize finishing transactions discovered during a coexistence scan.
        let startedWithDelegate = settings.purchaseDelegate() != nil
        let startedWithoutFinish = !shouldFinishTransactions
        let scanReadOnlyFinish = startedWithDelegate || startedWithoutFinish

        await flushPendingPurchases(allowFinish: !scanReadOnlyFinish)

        guard !Task.isCancelled, lifecycleGeneration == generation, shouldObserveStorePassively else { return }

        let unfinished = await recoverySources.unfinishedTransactions()
        for tx in unfinished {
            guard !Task.isCancelled, lifecycleGeneration == generation, shouldObserveStorePassively else { return }
            _ = await processVerifiedTransaction(
                tx,
                reason: .sync,
                requesterDistinctId: currentDistinctId,
                commercialContext: nil,
                readOnlyPassive: startedWithDelegate,
                readOnlyFinish: scanReadOnlyFinish
            )
        }

        guard !Task.isCancelled, lifecycleGeneration == generation, shouldObserveStorePassively else { return }
        let current = await recoverySources.currentEntitlements()
        for tx in current {
            guard !Task.isCancelled, lifecycleGeneration == generation, shouldObserveStorePassively else { return }
            _ = await processVerifiedTransaction(
                tx,
                reason: .sync,
                requesterDistinctId: currentDistinctId,
                commercialContext: nil,
                readOnlyPassive: startedWithDelegate,
                readOnlyFinish: scanReadOnlyFinish
            )
        }
    }

    /// Explicit entitlement scan for `restore()`, already-owned checkout claims, or passive delegate sync.
    func syncCurrentEntitlements(
        purpose: CurrentEntitlementSyncPurpose,
        for distinctId: String
    ) async -> CurrentEntitlementSyncResult {
        guard !testStoreEnabled, !previewSessionActive else { return CurrentEntitlementSyncResult() }
        let generation = lifecycleGeneration
        let isPassiveSync = purpose == .passiveSync
        if isPassiveSync && !shouldObserveStorePassively {
            return CurrentEntitlementSyncResult()
        }
        var result = CurrentEntitlementSyncResult()
        let entitlements = await recoverySources.currentEntitlements()
        for tx in entitlements {
            guard !Task.isCancelled, lifecycleGeneration == generation else { break }
            if isPassiveSync && !shouldObserveStorePassively {
                break
            }
            let reason = purpose.reason(forStoreProductId: tx.productId)
            let outcome = await processVerifiedTransaction(
                tx,
                reason: reason,
                requesterDistinctId: distinctId,
                commercialContext: nil,
                readOnlyPassive: isPassiveSync,
                readOnlyFinish: isPassiveSync
            )
            if reason != .sync {
                result.record(outcome)
            }
        }
        return result
    }

    /// Retries all unsynced outbox entries for the active customer immediately (e.g. before `spendFeature` or on foreground).
    func flushPendingPurchases(allowFinish: Bool = true) async {
        guard !testStoreEnabled, !previewSessionActive else { return }
        let currentDistinctId = identity.getDistinctId()
        let effectiveAllowFinish = allowFinish && shouldFinishTransactions
        let pending = entries.values
            .filter { $0.isUnsent && $0.distinctId == currentDistinctId }
            .sorted { $0.recordedAt < $1.recordedAt }

        for entry in pending {
            guard !Task.isCancelled else { break }
            let retainedFinish = effectiveAllowFinish ? pendingFinishHandlers[entry.transactionId] : nil
            _ = await submitAdmittedEntry(
                entry,
                finish: retainedFinish,
                persistedInitial: !outboxUnavailable,
                allowFinish: effectiveAllowFinish
            )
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
        if isStarted && !testStoreEnabled && !previewSessionActive {
            await recoverAndFlush()
        }
    }

    // MARK: - Private Submission & Persistence

    private func submitAdmittedEntry(
        _ entry: StoredTransactionEvidence,
        finish: (@Sendable () async -> Void)?,
        persistedInitial: Bool,
        allowFinish: Bool = true
    ) async -> PurchaseSyncOutcome {
        if let finish, allowFinish, entry.finishRequired, shouldFinishTransactions {
            pendingFinishHandlers[entry.transactionId] = finish
        }
        // Coalesce concurrent submissions for the exact same admissionId.
        if let existingTask = inFlightSubmissions[entry.admissionId] {
            return await existingTask.value
        }

        let task = Task<PurchaseSyncOutcome, Never> {
            await self.performAdmittedSubmission(
                entry,
                persistedInitial: persistedInitial,
                allowFinish: allowFinish
            )
        }
        inFlightSubmissions[entry.admissionId] = task
        let outcome = await task.value
        inFlightSubmissions.removeValue(forKey: entry.admissionId)
        return outcome
    }

    private func performAdmittedSubmission(
        _ entry: StoredTransactionEvidence,
        persistedInitial: Bool,
        allowFinish: Bool = true
    ) async -> PurchaseSyncOutcome {
        guard let currentEntry = entries[entry.transactionId],
              currentEntry.admissionId == entry.admissionId
        else {
            return .accepted
        }

        guard currentEntry.isUnsent else {
            if allowFinish,
               currentEntry.finishRequired,
               shouldFinishTransactions,
               persistedInitial,
               !outboxUnavailable,
               let finish = pendingFinishHandlers[currentEntry.transactionId]
            {
                await finish()
                pendingFinishHandlers.removeValue(forKey: currentEntry.transactionId)
                markFinished(transactionId: currentEntry.transactionId)
            }
            return .accepted
        }

        // Only submit while the entry's requester is still the active customer on this install.
        guard identity.getDistinctId() == currentEntry.distinctId else {
            return .failed
        }

        do {
            _ = try await syncCoordinator.submitPurchase(
                transactionJwt: currentEntry.transactionJws,
                reason: currentEntry.reason,
                expectedDistinctId: currentEntry.distinctId
            )
            guard entries[currentEntry.transactionId]?.admissionId == currentEntry.admissionId else {
                return .accepted
            }
            let now = dateProvider.now()
            entries[currentEntry.transactionId] = currentEntry.replacing(answeredAt: now)
            if let token = currentEntry.appAccountToken {
                var authorities = ownershipByToken[token]?.productAuthorities ?? [:]
                authorities[currentEntry.productId] = .nativeStoreKit
                let record = StoredPurchaseAccountOwnership(
                    scope: scope,
                    appAccountToken: token,
                    distinctId: currentEntry.distinctId,
                    productAuthorities: authorities
                )
                ownershipByToken[token] = record
                _ = ownershipStore.upsert(record)
            }
            let persistedAck = saveEvidence()

            // Gate StoreKit finishing strictly on durable persistence of BOTH initial evidence and acknowledgement.
            if allowFinish,
               currentEntry.finishRequired,
               shouldFinishTransactions,
               persistedInitial,
               persistedAck,
               !outboxUnavailable,
               entries[currentEntry.transactionId]?.admissionId == currentEntry.admissionId,
               let finish = pendingFinishHandlers[currentEntry.transactionId]
            {
                await finish()
                pendingFinishHandlers.removeValue(forKey: currentEntry.transactionId)
                markFinished(transactionId: currentEntry.transactionId)
            }
            await notifyReconcilingState()
            return .accepted
        } catch let error as NuxieSyncApiError {
            guard entries[currentEntry.transactionId]?.admissionId == currentEntry.admissionId else {
                return .failed
            }
            switch error {
            case .badRequest, .conflict:
                // Terminal refusal: mark answered AND clear finishRequired so passive recovery never
                // mistakes a refused receipt for an accepted one and finishes StoreKit.
                entries[currentEntry.transactionId] = markRefused(currentEntry, at: dateProvider.now())
                pendingFinishHandlers.removeValue(forKey: currentEntry.transactionId)
                _ = saveEvidence()
                await notifyReconcilingState()
                return .refused
            default:
                entries[currentEntry.transactionId] = currentEntry.replacingAfterFailedSend(at: dateProvider.now())
                _ = saveEvidence()
                await notifyReconcilingState()
                return .failed
            }
        } catch {
            if entries[currentEntry.transactionId]?.admissionId == currentEntry.admissionId {
                entries[currentEntry.transactionId] = currentEntry.replacingAfterFailedSend(at: dateProvider.now())
                _ = saveEvidence()
            }
            await notifyReconcilingState()
            return .failed
        }
    }

    private func matchPendingCheckoutBinding(
        for transaction: VerifiedStoreTransaction,
        now: Date
    ) -> (key: String, record: PendingPurchaseRecord)? {
        guard let pendingPurchaseStore else { return nil }
        guard case .value(let records) = pendingPurchaseStore.load() else { return nil }

        let activeCandidates = records.filter { _, record in
            guard record.scope == scope,
                  record.commercialContext.storeProductId == transaction.productId,
                  !record.priorOriginalTransactionIds.contains(transaction.originalTransactionId)
            else {
                return false
            }
            let ttl = record.state == .pending ? Self.pendingRecoveryTTL : Self.checkoutRecoveryTTL
            guard now.timeIntervalSince(record.recordedAt) <= ttl else { return false }
            if let txToken = transaction.appAccountToken {
                return record.appAccountToken == txToken
            }
            return record.distinctId == identity.getDistinctId()
        }
        return activeCandidates
            .sorted { $0.value.recordedAt > $1.value.recordedAt }
            .first
            .map { (key: $0.key, record: $0.value) }
    }

    private func consumePendingCheckoutBinding(forKey key: String) {
        guard let pendingPurchaseStore else { return }
        guard case .value(var records) = pendingPurchaseStore.load() else { return }
        guard records.removeValue(forKey: key) != nil else { return }
        _ = pendingPurchaseStore.save(records)
    }

    private func markCompletionDelivered(
        _ entry: StoredTransactionEvidence,
        at date: Date
    ) -> StoredTransactionEvidence {
        StoredTransactionEvidence(
            scope: entry.scope,
            transactionJws: entry.transactionJws,
            transactionId: entry.transactionId,
            originalTransactionId: entry.originalTransactionId,
            productId: entry.productId,
            distinctId: entry.distinctId,
            recordedAt: entry.recordedAt,
            productFeatureIds: entry.productFeatureIds,
            isRevoked: entry.isRevoked,
            finishRequired: entry.finishRequired,
            commercialContext: entry.commercialContext,
            checkoutCompletionEventId: entry.checkoutCompletionEventId,
            completionDeliveredAt: date,
            answeredAt: entry.answeredAt,
            appAccountToken: entry.appAccountToken,
            reason: entry.reason,
            storeKitEnvironment: entry.storeKitEnvironment,
            sendAttempts: entry.sendAttempts,
            retryDueAt: entry.retryDueAt,
            admissionId: entry.admissionId
        )
    }

    private func markRefused(
        _ entry: StoredTransactionEvidence,
        at date: Date
    ) -> StoredTransactionEvidence {
        StoredTransactionEvidence(
            scope: entry.scope,
            transactionJws: entry.transactionJws,
            transactionId: entry.transactionId,
            originalTransactionId: entry.originalTransactionId,
            productId: entry.productId,
            distinctId: entry.distinctId,
            recordedAt: entry.recordedAt,
            productFeatureIds: entry.productFeatureIds,
            isRevoked: entry.isRevoked,
            finishRequired: false,
            commercialContext: entry.commercialContext,
            checkoutCompletionEventId: entry.checkoutCompletionEventId,
            completionDeliveredAt: entry.completionDeliveredAt,
            answeredAt: date,
            appAccountToken: entry.appAccountToken,
            reason: entry.reason,
            storeKitEnvironment: entry.storeKitEnvironment,
            sendAttempts: entry.sendAttempts,
            retryDueAt: nil,
            admissionId: entry.admissionId
        )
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
        _ = saveEvidence()
    }

    private func scheduleRetryIfNeeded() {
        retryTask?.cancel()
        retryTask = nil
        guard isStarted, !testStoreEnabled, !previewSessionActive else { return }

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

    @discardableResult
    private func saveEvidence() -> Bool {
        guard !outboxUnavailable else { return false }
        if !evidenceStore.save(entries) {
            outboxUnavailable = true
            return false
        }
        return true
    }
}
