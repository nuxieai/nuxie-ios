import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Outcome of an in-place App2Web Breakout purchase triggered by a native Experience `purchase()` action.
enum WebBreakoutPurchaseOutcome: Equatable, Sendable {
    case completed
    case canceled
    case failed
}

/// Coordinates Web2App `/r/<token>` claim redemption and App2Web `/b/<entryToken>` Breakout
/// checkout with `SyncCoordinator`, `FeatureService`, and the host browser.
actor WebFunnelService {
    private final class BreakoutPurchaseWaiter: @unchecked Sendable {
        let id = UUID()
        let breakoutId: String
        private let lock = NSLock()
        private var continuation: CheckedContinuation<WebBreakoutPurchaseOutcome, Never>?
        private var settledOutcome: WebBreakoutPurchaseOutcome?

        init(breakoutId: String) {
            self.breakoutId = breakoutId
        }

        func attach(_ continuation: CheckedContinuation<WebBreakoutPurchaseOutcome, Never>) {
            let immediate: WebBreakoutPurchaseOutcome? = lock.withLock {
                if let settledOutcome {
                    return settledOutcome
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }

        @discardableResult
        func resolve(_ outcome: WebBreakoutPurchaseOutcome) -> Bool {
            let cont: CheckedContinuation<WebBreakoutPurchaseOutcome, Never>? = lock.withLock {
                guard settledOutcome == nil else { return nil }
                settledOutcome = outcome
                let current = continuation
                continuation = nil
                return current
            }
            cont?.resume(returning: outcome)
            return cont != nil
        }
    }

    private struct PendingBreakout {
        let breakoutId: String
        let reconcileUntil: Date
        let installId: UUID
        let personGeneration: UInt64
        var baselineFeatures: [String: FeatureAccess]
        var purchaseWaiter: BreakoutPurchaseWaiter?
    }

    private let coreInstanceId: UUID
    private let api: any WebFunnelApiProtocol
    private let syncCoordinator: SyncCoordinator
    private let features: FeatureService
    private let identity: IdentityService
    private let dateProvider: DateProviderProtocol
    private let sleepProvider: SleepProviderProtocol
    private let foregroundBreakoutGraceDelay: TimeInterval
    private let foregroundBreakoutRetryDelay: TimeInterval
    private let openURL: @Sendable (URL) async -> Bool
    private let onClaimRedeemed: @Sendable (WebClaimRedemptionResult, UInt64) async -> Void

    private var pendingBreakout: PendingBreakout?
    private var finalizingBreakoutWaiters: [UUID: BreakoutPurchaseWaiter] = [:]
    private var reconciliationTask: Task<Void, Never>?
    private var activeRedemptionCount: Int = 0
    private var redemptionIdleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var isStopped: Bool = false

    private static let maxClaimRetries = 2
    private static let minRetryDelay: TimeInterval = 0.1
    private static let maxRetryDelay: TimeInterval = 30.0
    private static let checkoutReconciliationLifetime: TimeInterval = 45 * 60
    private static let defaultForegroundBreakoutGraceDelay: TimeInterval = 0.5
    private static let defaultForegroundBreakoutRetryDelay: TimeInterval = 1.5
    private static let waiterExpiryGrace: TimeInterval = 30.0
    private static let minWaiterTimeout: TimeInterval = 60.0
    private static let maxWaiterTimeout: TimeInterval = 15 * 60
    private static let timeoutRedemptionGrace: TimeInterval = 15.0
    private static let maxRedemptionRewaits = 3

    init(
        coreInstanceId: UUID = UUID(),
        api: any WebFunnelApiProtocol,
        syncCoordinator: SyncCoordinator,
        features: FeatureService,
        identity: IdentityService,
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        sleepProvider: SleepProviderProtocol = SystemSleepProvider(),
        foregroundBreakoutGraceDelay: TimeInterval = WebFunnelService.defaultForegroundBreakoutGraceDelay,
        foregroundBreakoutRetryDelay: TimeInterval = WebFunnelService.defaultForegroundBreakoutRetryDelay,
        openURL: (@Sendable (URL) async -> Bool)? = nil,
        onClaimRedeemed: @escaping @Sendable (WebClaimRedemptionResult, UInt64) async -> Void = { _, _ in }
    ) {
        self.coreInstanceId = coreInstanceId
        self.api = api
        self.syncCoordinator = syncCoordinator
        self.features = features
        self.identity = identity
        self.dateProvider = dateProvider
        self.sleepProvider = sleepProvider
        self.foregroundBreakoutGraceDelay = max(0, foregroundBreakoutGraceDelay)
        self.foregroundBreakoutRetryDelay = max(0, foregroundBreakoutRetryDelay)
        self.openURL = openURL ?? { url in
            await Self.defaultOpenURL(url)
        }
        self.onClaimRedeemed = onClaimRedeemed
    }

    // MARK: - Web2App Claim Redemption

    /// Flushes `/v1/sync`, redeems `token` via `POST /v1/web/claims/redeem`, forces a post-commit
    /// `/v1/sync` refresh via `FeatureService`, and notifies the host delegate if the initiating
    /// identity is still active.
    func redeemClaim(
        token rawToken: String,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebClaimRedemptionResult {
        guard !isStopped else { throw CancellationError() }
        guard let token = WebClaimURLParser.validateToken(rawToken) else {
            throw WebFunnelError(
                code: "invalid_token",
                message: "Claim token must be 16 to 256 base64url characters.",
                isRetryable: false
            )
        }

        activeRedemptionCount += 1
        defer { finishActiveRedemption() }

        // Pin the initiating identity & install BEFORE suspending on `/v1/sync` so a concurrent
        // account switch or reset can never bind the token to a different customer.
        let startIdentity = identity.snapshot()
        if let expectedPersonGeneration, startIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }
        let startDistinctId = startIdentity.distinctId
        guard !startDistinctId.isEmpty, startDistinctId.utf8.count <= 2048 else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "Active distinctId is invalid for claim redemption.",
                isRetryable: false
            )
        }
        let initialInstall = await syncCoordinator.installState()
        guard !initialInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before redeeming a web claim.",
                statusCode: 410,
                isRetryable: false
            )
        }
        let startInstallId = initialInstall.installId

        // Flush `/v1/sync` first so this mobile install and active `distinct_id` exist in Device
        // (and any pending `identify()` transition is already persisted server-side).
        _ = try await syncBeforeWebCall(
            expectedIdentity: startIdentity,
            expectedInstallId: startInstallId,
            forceFullSync: false
        )

        var attempt = 0
        let result: WebClaimRedemptionResult
        while true {
            try Task.checkCancellation()
            try verifyPinnedIdentity(
                expectedIdentity: startIdentity,
                expectedInstallId: startInstallId,
                currentInstall: await syncCoordinator.installState()
            )

            do {
                result = try await api.redeemClaim(
                    token: token,
                    installId: startInstallId,
                    distinctId: startDistinctId
                )
                break
            } catch let error as WebFunnelError {
                guard attempt < Self.maxClaimRetries else {
                    throw error
                }
                if error.statusCode == 403 && error.code == "claim_recipient_unverified" {
                    attempt += 1
                    LogDebug("Web claim recipient unverified; resyncing install before retry \(attempt, privacy: .publicValue)")
                    _ = try await syncBeforeWebCall(
                        expectedIdentity: startIdentity,
                        expectedInstallId: startInstallId,
                        forceFullSync: true
                    )
                    continue
                }
                let isBusyOrUnavailable = (error.statusCode == 409 && error.code == "claim_redemption_in_progress")
                    || error.statusCode == 503
                guard isBusyOrUnavailable else {
                    throw error
                }
                attempt += 1
                let backoff = Double(1 << (attempt - 1)) // 1s, 2s
                let serverHint = error.retryAfter ?? 0
                let delay = min(
                    max(max(serverHint, backoff), Self.minRetryDelay),
                    Self.maxRetryDelay
                )
                LogDebug("Web claim redemption busy (\(error.code, privacy: .publicValue)); retrying attempt \(attempt, privacy: .publicValue)")
                try await sleepProvider.sleep(for: delay)
            }
        }

        // Only clear the pending Breakout when both the return kind and breakout ID match.
        // Move any awaiting native purchase waiter into `finalizingBreakoutWaiters` so concurrent
        // foreground reconciliation cannot race it to `.canceled`, while `handleIdentityChanged()`
        // and `stop()` can still cancel it if the customer switches mid-refresh.
        var matchedBreakoutWaiter: BreakoutPurchaseWaiter?
        if result.isBreakoutReturn,
           let breakoutId = result.breakoutId,
           let pending = pendingBreakout,
           pending.breakoutId == breakoutId {
            matchedBreakoutWaiter = pending.purchaseWaiter
            if let waiter = matchedBreakoutWaiter {
                finalizingBreakoutWaiters[waiter.id] = waiter
            }
            pendingBreakout = nil
        }
        defer {
            if let waiter = matchedBreakoutWaiter {
                finalizingBreakoutWaiters.removeValue(forKey: waiter.id)
                waiter.resolve(.canceled)
            }
        }

        // Refresh full account facts & `$web_handoff` properties via a non-coalescing post-commit
        // `/v1/sync`. The single-use claim token is already spent server-side, so a transient
        // refresh failure must not discard `result`, and superseded identities must not fire
        // delegate callbacks or report `.completed` onto the previous customer's purchase.
        let postCommitInstall = await syncCoordinator.installState()
        let stillSameCustomer = !isStopped
            && identity.snapshot().personGeneration == startIdentity.personGeneration
            && postCommitInstall.installId == startInstallId
            && !postCommitInstall.isTombstoned

        if stillSameCustomer {
            var refreshedAfterClaim: [String: FeatureAccess]?
            do {
                refreshedAfterClaim = try await features.refreshFeatures(forceFullSync: true)
            } catch is CancellationError {
                // Keep post-commit refresh cancellation non-fatal for the already-redeemed result.
            } catch {
                LogWarning("Post-claim feature refresh failed; background sync will reconcile: \(error)")
            }

            // If a different claim redeemed while another Breakout purchase is awaiting manual
            // foreground confirmation, fold only the features attributable to that unrelated claim
            // into the waiting Breakout's baseline so unrelated grants cannot trigger false
            // positives without masking an independent Breakout payment's grants.
            if matchedBreakoutWaiter == nil,
               let refreshedAfterClaim,
               var currentPending = pendingBreakout,
               currentPending.personGeneration == startIdentity.personGeneration,
               currentPending.installId == startInstallId {
                let claimedFeatureIds = Set(result.features.keys).union(
                    result.entitlements.compactMap { $0.value ? $0.key : nil }
                )
                for featureId in claimedFeatureIds {
                    if let updated = refreshedAfterClaim[featureId] {
                        currentPending.baselineFeatures[featureId] = updated
                    }
                }
                pendingBreakout = currentPending
            }

            let postRefreshInstall = await syncCoordinator.installState()
            let stillSameAfterRefresh = !isStopped
                && identity.snapshot().personGeneration == startIdentity.personGeneration
                && postRefreshInstall.installId == startInstallId
                && !postRefreshInstall.isTombstoned

            if let waiter = matchedBreakoutWaiter {
                finalizingBreakoutWaiters.removeValue(forKey: waiter.id)
                waiter.resolve(stillSameAfterRefresh ? .completed : .canceled)
            }

            if stillSameAfterRefresh {
                await onClaimRedeemed(result, startIdentity.personGeneration)
            }
        } else if let waiter = matchedBreakoutWaiter {
            finalizingBreakoutWaiters.removeValue(forKey: waiter.id)
            waiter.resolve(.canceled)
        }

        return result
    }

    // MARK: - App2Web Breakout Checkout

    /// Ensures the mobile install is synced with Device and pre-stages a Breakout checkout session.
    func prepareBreakout(
        _ request: WebBreakoutRequest,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebBreakoutSession {
        guard !isStopped else { throw CancellationError() }
        let normalized = try validateBreakoutRequest(request)

        let startIdentity = identity.snapshot()
        if let expectedPersonGeneration, startIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }
        let startDistinctId = startIdentity.distinctId
        guard !startDistinctId.isEmpty, startDistinctId.count <= 200 else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "Breakout checkout requires a distinctId between 1 and 200 characters.",
                isRetryable: false
            )
        }
        let initialInstall = await syncCoordinator.installState()
        guard !initialInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before starting Breakout checkout.",
                statusCode: 410,
                isRetryable: false
            )
        }
        let startInstallId = initialInstall.installId

        // Ensure the mobile install row exists on Device before opening `/b/<entryToken>`, which
        // verifies mobile install ownership before creating a Stripe Checkout Session.
        _ = try await syncBeforeWebCall(
            expectedIdentity: startIdentity,
            expectedInstallId: startInstallId,
            forceFullSync: false
        )

        try verifyPinnedIdentity(
            expectedIdentity: startIdentity,
            expectedInstallId: startInstallId,
            currentInstall: await syncCoordinator.installState()
        )

        let rawSession = try await api.prepareBreakout(
            request: normalized,
            installId: startInstallId,
            distinctId: startDistinctId
        )

        try verifyPinnedIdentity(
            expectedIdentity: startIdentity,
            expectedInstallId: startInstallId,
            currentInstall: await syncCoordinator.installState()
        )

        let scope = WebBreakoutScope(
            coreInstanceId: coreInstanceId,
            installId: startInstallId,
            distinctId: startDistinctId,
            personGeneration: startIdentity.personGeneration
        )
        return WebBreakoutSession(
            breakoutId: rawSession.breakoutId,
            entryURL: rawSession.entryURL,
            expiresAt: rawSession.expiresAt,
            preparedScope: scope
        )
    }

    /// Opens a prepared Breakout session in the external browser and arms foreground recovery.
    func openBreakout(
        _ session: WebBreakoutSession,
        expectedPersonGeneration: UInt64? = nil
    ) async throws {
        try await openBreakoutInternal(
            session,
            expectedPersonGeneration: expectedPersonGeneration,
            purchaseWaiter: nil
        )
    }

    private func openBreakoutInternal(
        _ session: WebBreakoutSession,
        expectedPersonGeneration: UInt64?,
        purchaseWaiter: BreakoutPurchaseWaiter?
    ) async throws {
        guard !isStopped else { throw CancellationError() }
        guard WebClaimURLParser.isSafeWebDestination(session.entryURL) else {
            throw WebFunnelError(
                code: "invalid_url",
                message: "Breakout entry URL must use https.",
                isRetryable: false
            )
        }

        let currentInstall = await syncCoordinator.installState()
        let snapshot = await syncCoordinator.currentState()
        guard !isStopped, !Task.isCancelled else { throw CancellationError() }
        guard !currentInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before opening Breakout checkout.",
                statusCode: 410,
                isRetryable: false
            )
        }

        // Re-read live identity AFTER asynchronous store reads so an account switch during
        // suspension can never launch the previous customer's checkout URL.
        let liveIdentity = identity.snapshot()
        if let expectedPersonGeneration, liveIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }
        if let scope = session.preparedScope {
            guard scope.coreInstanceId == coreInstanceId,
                  scope.installId == currentInstall.installId,
                  scope.personGeneration == liveIdentity.personGeneration,
                  scope.distinctId == liveIdentity.distinctId
            else {
                throw WebFunnelError(
                    code: "breakout_identity_mismatch",
                    message: "Breakout checkout session belongs to a different account or install; prepare a fresh session.",
                    isRetryable: false
                )
            }
        }

        let adjustedNow = snapshot.adjustedNow(localNow: dateProvider.now())
        guard session.expiresAt > adjustedNow else {
            throw WebFunnelError(
                code: "breakout_expired",
                message: "Breakout checkout session has expired; prepare a fresh session.",
                statusCode: 410,
                isRetryable: false
            )
        }

        guard !isStopped, !Task.isCancelled else { throw CancellationError() }

        let baselineFeatures = Self.evaluateFeatures(from: snapshot, at: adjustedNow)
        let reconcileUntil = max(
            session.expiresAt,
            adjustedNow.addingTimeInterval(Self.checkoutReconciliationLifetime)
        )
        let supersededWaiter = pendingBreakout?.purchaseWaiter
        pendingBreakout = PendingBreakout(
            breakoutId: session.breakoutId,
            reconcileUntil: reconcileUntil,
            installId: currentInstall.installId,
            personGeneration: liveIdentity.personGeneration,
            baselineFeatures: baselineFeatures,
            purchaseWaiter: purchaseWaiter
        )
        supersededWaiter?.resolve(.canceled)

        let opened = await openURL(session.entryURL)
        if !opened {
            if pendingBreakout?.breakoutId == session.breakoutId {
                pendingBreakout = nil
            }
            purchaseWaiter?.resolve(.failed)
            throw WebFunnelError(
                code: "browser_launch_failed",
                message: "Unable to open the Breakout checkout URL in the system browser.",
                isRetryable: false
            )
        }
    }

    /// Prepares and opens a Breakout checkout session for an in-place native Experience
    /// `purchase()` action, suspending until a matching `breakout_return` claim redeems,
    /// confirmed manual-return access reconciliation completes, or the user returns without
    /// purchasing. Never dismisses the active Experience.
    func purchaseViaBreakout(
        _ request: WebBreakoutRequest,
        expectedPersonGeneration: UInt64
    ) async -> WebBreakoutPurchaseOutcome {
        guard !Task.isCancelled else { return .canceled }
        guard !isStopped else { return .failed }
        guard identity.snapshot().personGeneration == expectedPersonGeneration else {
            LogInfo("Nux: Web Breakout purchase refused: the person it was asked for is no longer here")
            return .failed
        }

        let session: WebBreakoutSession
        do {
            session = try await prepareBreakout(
                request,
                expectedPersonGeneration: expectedPersonGeneration
            )
        } catch is CancellationError {
            return Task.isCancelled ? .canceled : .failed
        } catch {
            LogWarning("Nux: Web Breakout prepare failed: \(error)")
            return .failed
        }

        guard !Task.isCancelled else { return .canceled }

        let waiter = BreakoutPurchaseWaiter(breakoutId: session.breakoutId)
        do {
            try await openBreakoutInternal(
                session,
                expectedPersonGeneration: session.preparedScope?.personGeneration ?? expectedPersonGeneration,
                purchaseWaiter: waiter
            )
        } catch is CancellationError {
            waiter.resolve(.canceled)
            return Task.isCancelled ? .canceled : .failed
        } catch {
            waiter.resolve(.failed)
            LogWarning("Nux: Web Breakout open failed: \(error)")
            return .failed
        }

        let currentSnapshot = await syncCoordinator.currentState()
        let adjustedNow = currentSnapshot.adjustedNow(localNow: dateProvider.now())
        let remaining = session.expiresAt.timeIntervalSince(adjustedNow) + Self.waiterExpiryGrace
        let timeoutSeconds = min(max(remaining, Self.minWaiterTimeout), Self.maxWaiterTimeout)

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleWaiterTimeout(
                waiterId: waiter.id,
                breakoutId: session.breakoutId
            )
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.attach(continuation)
            }
        } onCancel: {
            timeoutTask.cancel()
            waiter.resolve(.canceled)
            Task { [weak self] in
                await self?.detachBreakoutWaiter(waiterId: waiter.id, breakoutId: session.breakoutId)
            }
        }
    }

    /// Prepares a Breakout session and immediately opens it in the external browser.
    func startBreakout(
        _ request: WebBreakoutRequest,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebBreakoutSession {
        let session = try await prepareBreakout(
            request,
            expectedPersonGeneration: expectedPersonGeneration
        )
        try await openBreakout(
            session,
            expectedPersonGeneration: session.preparedScope?.personGeneration ?? expectedPersonGeneration
        )
        return session
    }

    /// Schedules foreground Breakout reconciliation off the FIFO facade admission queue so slow
    /// or offline browser returns never stall identity changes, cached reads, or return links.
    func scheduleForegroundReconciliation() {
        guard !isStopped, pendingBreakout != nil else { return }
        reconciliationTask?.cancel()
        reconciliationTask = Task { [weak self] in
            await self?.reconcilePendingBreakoutOnForeground()
        }
    }

    /// Refreshes entitlements when returning to the foreground after an opened Breakout session,
    /// clearing the pending Breakout once newly granted or extended access is confirmed.
    ///
    /// When an in-place native Experience `purchase()` action is waiting on this Breakout, waits a
    /// brief grace window (and yields to any in-flight `redeemClaim`) so Universal Link returns win
    /// cleanly over manual-return cancellation, then confirms access or unblocks the waiting
    /// purchase with `.canceled` while preserving passive entitlement reconciliation.
    func reconcilePendingBreakoutOnForeground() async {
        guard !isStopped, let initialPending = pendingBreakout else { return }

        if initialPending.purchaseWaiter != nil {
            if activeRedemptionCount == 0, foregroundBreakoutGraceDelay > 0 {
                do {
                    try await sleepProvider.sleep(for: foregroundBreakoutGraceDelay)
                } catch is CancellationError {
                    return
                } catch {
                    // Ignore sleep errors and proceed to reconciliation.
                }
            }
            while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                await waitForActiveRedemptions()
            }
            guard !isStopped, !Task.isCancelled else { return }
        }

        guard let pending = pendingBreakout, pending.breakoutId == initialPending.breakoutId else {
            return
        }

        let currentInstall = await syncCoordinator.installState()
        let currentSnapshot = await syncCoordinator.currentState()
        let currentIdentity = identity.snapshot()
        let adjustedNow = currentSnapshot.adjustedNow(localNow: dateProvider.now())

        if isStopped
            || currentInstall.isTombstoned
            || pending.installId != currentInstall.installId
            || pending.personGeneration != currentIdentity.personGeneration
            || pending.reconcileUntil <= adjustedNow {
            if pendingBreakout?.breakoutId == pending.breakoutId {
                let waiter = pendingBreakout?.purchaseWaiter
                pendingBreakout = nil
                waiter?.resolve(.canceled)
            }
            return
        }

        let confirmedFirstAttempt = await refreshAndConfirmBreakoutAccess(for: pending)
        if confirmedFirstAttempt || Task.isCancelled || isStopped {
            return
        }

        guard let activeWaiter = pendingBreakout?.breakoutId == pending.breakoutId
            ? pendingBreakout?.purchaseWaiter
            : nil
        else {
            return
        }

        if activeRedemptionCount == 0, foregroundBreakoutRetryDelay > 0 {
            do {
                try await sleepProvider.sleep(for: foregroundBreakoutRetryDelay)
            } catch is CancellationError {
                return
            } catch {
                // Ignore sleep errors and proceed to confirmation pass.
            }
        }
        while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
            await waitForActiveRedemptions()
        }
        guard !isStopped, !Task.isCancelled else { return }

        guard let rechecked = pendingBreakout, rechecked.breakoutId == pending.breakoutId else {
            return
        }

        let confirmedSecondAttempt = await refreshAndConfirmBreakoutAccess(for: rechecked)
        if confirmedSecondAttempt || Task.isCancelled || isStopped {
            return
        }

        // Recheck active redemptions before detaching the waiter as `.canceled` so a matching
        // return claim that began during the second feature refresh can finish first.
        var redemptionRewaits = 0
        while activeRedemptionCount > 0 && redemptionRewaits < Self.maxRedemptionRewaits {
            redemptionRewaits += 1
            await waitForActiveRedemptions()
            guard !isStopped, !Task.isCancelled else { return }
            guard let afterRedemption = pendingBreakout,
                  afterRedemption.breakoutId == pending.breakoutId,
                  afterRedemption.purchaseWaiter?.id == activeWaiter.id
            else {
                return
            }
            let confirmedAfterRedemption = await refreshAndConfirmBreakoutAccess(for: afterRedemption)
            if confirmedAfterRedemption || Task.isCancelled || isStopped {
                return
            }
        }

        // Unblock the waiting native paywall in place while retaining passive `pendingBreakout`
        // reconciliation until `reconcileUntil` so delayed payment settlements still unlock later.
        detachAndResolveWaiter(
            waiterId: activeWaiter.id,
            breakoutId: pending.breakoutId,
            outcome: .canceled
        )
    }

    func handleIdentityChanged() {
        let waiter = pendingBreakout?.purchaseWaiter
        pendingBreakout = nil
        waiter?.resolve(.canceled)
        let finalizing = Array(finalizingBreakoutWaiters.values)
        finalizingBreakoutWaiters.removeAll()
        finalizing.forEach { $0.resolve(.canceled) }
        reconciliationTask?.cancel()
        reconciliationTask = nil
        resumeAllRedemptionIdleWaiters()
    }

    func stop() {
        isStopped = true
        let waiter = pendingBreakout?.purchaseWaiter
        pendingBreakout = nil
        waiter?.resolve(.canceled)
        let finalizing = Array(finalizingBreakoutWaiters.values)
        finalizingBreakoutWaiters.removeAll()
        finalizing.forEach { $0.resolve(.canceled) }
        reconciliationTask?.cancel()
        reconciliationTask = nil
        resumeAllRedemptionIdleWaiters()
    }

    private func refreshAndConfirmBreakoutAccess(for pending: PendingBreakout) async -> Bool {
        do {
            let refreshed = try await features.refreshFeatures(forceFullSync: true)
            if Self.hasNewOrExtendedAccess(from: pending.baselineFeatures, to: refreshed) {
                if pendingBreakout?.breakoutId == pending.breakoutId {
                    let waiter = pendingBreakout?.purchaseWaiter
                    pendingBreakout = nil
                    waiter?.resolve(.completed)
                }
                return true
            }
            return false
        } catch is CancellationError {
            return false
        } catch {
            LogDebug("Foreground Breakout reconciliation refresh failed: \(error)")
            return false
        }
    }

    private func handleWaiterTimeout(waiterId: UUID, breakoutId: String) async {
        // If a return claim redemption is already in flight when the timeout fires, allow it a
        // short bounded grace period to finish so a near-deadline payment isn't canceled mid-redeem.
        if activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
            let graceTask = Task { [weak self] in
                await self?.waitForActiveRedemptions()
            }
            let capTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(Self.timeoutRedemptionGrace * 1_000_000_000))
                graceTask.cancel()
            }
            await graceTask.value
            capTask.cancel()
        }
        detachAndResolveWaiter(
            waiterId: waiterId,
            breakoutId: breakoutId,
            outcome: .canceled
        )
    }

    private func detachBreakoutWaiter(waiterId: UUID, breakoutId: String) {
        guard var current = pendingBreakout,
              current.breakoutId == breakoutId,
              current.purchaseWaiter?.id == waiterId
        else {
            return
        }
        current.purchaseWaiter = nil
        pendingBreakout = current
    }

    private func detachAndResolveWaiter(
        waiterId: UUID,
        breakoutId: String,
        outcome: WebBreakoutPurchaseOutcome
    ) {
        guard var current = pendingBreakout,
              current.breakoutId == breakoutId,
              let waiter = current.purchaseWaiter,
              waiter.id == waiterId
        else {
            return
        }
        current.purchaseWaiter = nil
        pendingBreakout = current
        waiter.resolve(outcome)
    }

    private func finishActiveRedemption() {
        activeRedemptionCount = max(0, activeRedemptionCount - 1)
        if activeRedemptionCount == 0 {
            resumeAllRedemptionIdleWaiters()
        }
    }

    private func waitForActiveRedemptions() async {
        guard activeRedemptionCount > 0, !isStopped, !Task.isCancelled else { return }
        let waiterId = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if activeRedemptionCount == 0 || isStopped || Task.isCancelled {
                    continuation.resume()
                } else {
                    redemptionIdleWaiters[waiterId] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelRedemptionIdleWaiter(waiterId)
            }
        }
    }

    private func cancelRedemptionIdleWaiter(_ id: UUID) {
        redemptionIdleWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumeAllRedemptionIdleWaiters() {
        let waiters = redemptionIdleWaiters.values
        redemptionIdleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: - Helpers

    private func syncBeforeWebCall(
        expectedIdentity: IdentitySnapshot,
        expectedInstallId: UUID,
        forceFullSync: Bool
    ) async throws -> SyncStateSnapshot {
        guard !isStopped else { throw CancellationError() }
        let snapshot: SyncStateSnapshot
        do {
            var synced = try await syncCoordinator.sync(forceFullSync: forceFullSync)
            // If an out-of-scope Nux report caused a deferred sync with no confirmed server
            // identity yet, force a full non-deferred sync so Device registers `(installId, distinctId)`.
            if !forceFullSync && synced.distinctId == nil {
                synced = try await syncCoordinator.sync(forceFullSync: true)
            }
            snapshot = synced
        } catch is CancellationError {
            throw CancellationError()
        } catch SyncCoordinatorError.tombstoned {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been erased; call reset() before continuing.",
                statusCode: 410,
                isRetryable: false
            )
        } catch SyncCoordinatorError.installResetInFlight,
                SyncCoordinatorError.identityChangedInFlight {
            throw CancellationError()
        } catch let error as NuxieSyncApiError {
            throw Self.mapSyncApiError(error)
        } catch {
            throw WebFunnelError(
                code: "sync_failed",
                message: "Failed to sync install before web funnel request: \(error.localizedDescription)",
                isRetryable: true
            )
        }

        guard !snapshot.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been erased; call reset() before continuing.",
                statusCode: 410,
                isRetryable: false
            )
        }
        guard !isStopped,
              identity.snapshot().personGeneration == expectedIdentity.personGeneration,
              snapshot.installId == expectedInstallId,
              snapshot.distinctId == expectedIdentity.distinctId
        else {
            throw CancellationError()
        }
        return snapshot
    }

    private func verifyPinnedIdentity(
        expectedIdentity: IdentitySnapshot,
        expectedInstallId: UUID,
        currentInstall: SyncInstallState
    ) throws {
        guard !isStopped else { throw CancellationError() }
        guard !currentInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before continuing.",
                statusCode: 410,
                isRetryable: false
            )
        }
        guard identity.snapshot().personGeneration == expectedIdentity.personGeneration,
              currentInstall.installId == expectedInstallId,
              identity.snapshot().distinctId == expectedIdentity.distinctId
        else {
            throw CancellationError()
        }
    }

    private static func mapSyncApiError(_ error: NuxieSyncApiError) -> WebFunnelError {
        switch error {
        case .gone(let message):
            return WebFunnelError(
                code: "install_tombstoned",
                message: message,
                statusCode: 410,
                isRetryable: false
            )
        case .unauthorized(let message):
            return WebFunnelError(
                code: "unauthorized",
                message: message,
                statusCode: 401,
                isRetryable: false
            )
        case .badRequest(let message):
            return WebFunnelError(
                code: "bad_request",
                message: message,
                statusCode: 400,
                isRetryable: false
            )
        case .notFound(let message):
            return WebFunnelError(
                code: "not_found",
                message: message,
                statusCode: 404,
                isRetryable: false
            )
        case .payloadTooLarge(let message):
            return WebFunnelError(
                code: "payload_too_large",
                message: message,
                statusCode: 413,
                isRetryable: false
            )
        case .rateLimited(let retryAfter, let message):
            return WebFunnelError(
                code: "rate_limited",
                message: message,
                statusCode: 429,
                retryAfter: retryAfter,
                isRetryable: true
            )
        case .serviceUnavailable(let retryAfter, let message):
            return WebFunnelError(
                code: "service_unavailable",
                message: message,
                statusCode: 503,
                retryAfter: retryAfter,
                isRetryable: true
            )
        case .httpError(let statusCode, let message, let retryAfter):
            return WebFunnelError(
                code: "sync_failed",
                message: message,
                statusCode: statusCode,
                retryAfter: retryAfter,
                isRetryable: statusCode == 429 || statusCode >= 500
            )
        case .invalidURL:
            return WebFunnelError(
                code: "invalid_url",
                message: error.localizedDescription,
                isRetryable: false
            )
        case .decodingError(let description):
            return WebFunnelError(
                code: "decoding_error",
                message: description,
                isRetryable: false
            )
        case .timeout, .invalidResponse, .transportError, .syncGap, .syncFirstRequired, .conflict, .moved:
            return WebFunnelError(
                code: "sync_failed",
                message: "Failed to sync install before web funnel request: \(error.localizedDescription)",
                retryAfter: error.retryAfter,
                isRetryable: true
            )
        }
    }

    private static func evaluateFeatures(
        from snapshot: SyncStateSnapshot,
        at now: Date
    ) -> [String: FeatureAccess] {
        guard let facts = snapshot.facts else { return [:] }
        var result: [String: FeatureAccess] = [:]
        result.reserveCapacity(facts.access.count)
        for (key, entry) in facts.access {
            result[key] = FeatureAccess.evaluate(
                featureId: key,
                entry: entry,
                requiredBalance: 1,
                at: now
            )
        }
        return result
    }

    private static func hasNewOrExtendedAccess(
        from baseline: [String: FeatureAccess],
        to refreshed: [String: FeatureAccess]
    ) -> Bool {
        for (featureId, next) in refreshed where next.allowed {
            guard let prev = baseline[featureId], prev.allowed else {
                return true
            }
            if next.unlimited && !prev.unlimited {
                return true
            }
            if let nextBalance = next.balance, nextBalance > (prev.balance ?? 0) {
                return true
            }
            switch (prev.ends, next.ends) {
            case (.some, .none):
                return true
            case let (.some(prevEnds), .some(nextEnds)) where nextEnds > prevEnds:
                return true
            default:
                break
            }
        }
        return false
    }

    private func validateBreakoutRequest(_ request: WebBreakoutRequest) throws -> WebBreakoutRequest {
        let experienceId = request.experienceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebClaimURLParser.isSafeSegment(experienceId) else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "experienceId must be 1 to 128 ASCII letters, digits, hyphens, or underscores.",
                isRetryable: false
            )
        }

        let productId = request.productId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !productId.isEmpty, productId.count <= 256 else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "productId must be 1 to 256 characters.",
                isRetryable: false
            )
        }

        let variantId: String?
        if let rawVariant = request.variantId {
            let trimmed = rawVariant.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 128 else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "variantId must be 1 to 128 characters when provided.",
                    isRetryable: false
                )
            }
            variantId = trimmed
        } else {
            variantId = nil
        }

        let locale: String?
        if let rawLocale = request.locale {
            let trimmed = rawLocale.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 64 else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "locale must be 1 to 64 characters when provided.",
                    isRetryable: false
                )
            }
            locale = trimmed
        } else {
            locale = nil
        }

        let customerEmail: String?
        if let rawEmail = request.customerEmail {
            let trimmed = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isPlausibleEmail(trimmed) else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "customerEmail must be a valid email address when provided.",
                    isRetryable: false
                )
            }
            customerEmail = trimmed
        } else {
            customerEmail = nil
        }

        return WebBreakoutRequest(
            experienceId: experienceId,
            productId: productId,
            variantId: variantId,
            locale: locale,
            screenState: request.screenState,
            customerEmail: customerEmail
        )
    }

    private static func isPlausibleEmail(_ email: String) -> Bool {
        guard email.count >= 3, email.count <= 320 else { return false }
        for scalar in email.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F { return false }
        }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    private static func defaultOpenURL(_ url: URL) async -> Bool {
        #if canImport(UIKit)
        return await openOnUIApplication(url)
        #elseif canImport(AppKit)
        return await MainActor.run {
            NSWorkspace.shared.open(url)
        }
        #else
        return false
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    private static func openOnUIApplication(_ url: URL) async -> Bool {
        await UIApplication.shared.open(url)
    }
    #endif
}
