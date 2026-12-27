import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Coordinates Web2App `/r/<token>` claim redemption and App-to-Web surface sessions
/// (`/v1/web/sessions/*`) with `SyncCoordinator`, `FeatureService`, `PrimerExperienceRunner`,
/// and the host browser.
actor WebFunnelService {
    private struct PendingWebSession {
        let sessionId: String
        let authoredExperienceId: String?
        let experienceId: String?
        let targetRoute: String?
        let reconcileUntil: Date
        let installId: UUID
        let personGeneration: UInt64
        var hasWaitingExperience: Bool
    }

    private struct PrestageEntry {
        let request: WebSessionRequest
        let scope: WebSessionScope
        let session: WebSession
    }

    private let coreInstanceId: UUID
    private let api: any WebFunnelApiProtocol
    private let syncCoordinator: SyncCoordinator
    private let features: FeatureService
    private let identity: IdentityService
    private let dateProvider: DateProviderProtocol
    private let sleepProvider: SleepProviderProtocol
    private let foregroundSessionGraceDelay: TimeInterval
    private let foregroundSessionRetryDelay: TimeInterval
    private let openURL: @Sendable (URL) async -> Bool
    private let onClaimRedeemed: @Sendable (WebClaimRedemptionResult, UInt64) async -> Void
    private let onClaimFailed: @Sendable (WebFunnelError, UInt64) async -> Void
    private let onWebSessionReturn: @Sendable (PrimerWebSurfaceReturn) async -> Void

    private var pendingSession: PendingWebSession?
    private var preStagedSessions: [PrestageEntry] = []
    private var reconciliationTask: Task<Void, Never>?
    private var activeRedemptionCount: Int = 0
    private var redemptionIdleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var isStopped: Bool = false

    private static let maxClaimRetries = 2
    private static let minRetryDelay: TimeInterval = 0.1
    private static let maxRetryDelay: TimeInterval = 30.0
    private static let sessionReconciliationLifetime: TimeInterval = 45 * 60
    private static let defaultForegroundSessionGraceDelay: TimeInterval = 0.5
    private static let defaultForegroundSessionRetryDelay: TimeInterval = 1.5
    private static let minPrestageRemainingLifetime: TimeInterval = 15.0
    private static let maxPrestageCacheSize = 8

    init(
        coreInstanceId: UUID = UUID(),
        api: any WebFunnelApiProtocol,
        syncCoordinator: SyncCoordinator,
        features: FeatureService,
        identity: IdentityService,
        dateProvider: DateProviderProtocol = SystemDateProvider(),
        sleepProvider: SleepProviderProtocol = SystemSleepProvider(),
        foregroundSessionGraceDelay: TimeInterval = WebFunnelService.defaultForegroundSessionGraceDelay,
        foregroundSessionRetryDelay: TimeInterval = WebFunnelService.defaultForegroundSessionRetryDelay,
        openURL: (@Sendable (URL) async -> Bool)? = nil,
        onClaimRedeemed: @escaping @Sendable (WebClaimRedemptionResult, UInt64) async -> Void = { _, _ in },
        onClaimFailed: @escaping @Sendable (WebFunnelError, UInt64) async -> Void = { _, _ in },
        onWebSessionReturn: @escaping @Sendable (PrimerWebSurfaceReturn) async -> Void = { _ in }
    ) {
        self.coreInstanceId = coreInstanceId
        self.api = api
        self.syncCoordinator = syncCoordinator
        self.features = features
        self.identity = identity
        self.dateProvider = dateProvider
        self.sleepProvider = sleepProvider
        self.foregroundSessionGraceDelay = max(0, foregroundSessionGraceDelay)
        self.foregroundSessionRetryDelay = max(0, foregroundSessionRetryDelay)
        self.openURL = openURL ?? { url in
            await Self.defaultOpenURL(url)
        }
        self.onClaimRedeemed = onClaimRedeemed
        self.onClaimFailed = onClaimFailed
        self.onWebSessionReturn = onWebSessionReturn
    }

    // MARK: - Web2App & Session Return Claim Redemption

    /// Flushes `/v1/sync`, redeems `token` via `POST /v1/web/claims/redeem`, forces a post-commit
    /// `/v1/sync` refresh via `FeatureService`, dispatches any waiting native Experience return,
    /// and notifies the host delegate if the initiating identity is still active.
    func redeemClaim(
        token rawToken: String,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebClaimRedemptionResult {
        try await redeemClaimInternal(
            token: rawToken,
            expectedPersonGeneration: expectedPersonGeneration,
            reconcilingSessionId: nil
        )
    }

    private func redeemClaimInternal(
        token rawToken: String,
        expectedPersonGeneration: UInt64?,
        reconcilingSessionId: String?
    ) async throws -> WebClaimRedemptionResult {
        guard !isStopped else { throw CancellationError() }

        let startIdentity = identity.snapshot()
        if let expectedPersonGeneration, startIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }

        guard let token = WebClaimURLParser.validateToken(rawToken) else {
            let error = WebFunnelError(
                code: "invalid_token",
                message: "Claim token must be 16 to 256 base64url characters.",
                isRetryable: false
            )
            await notifyClaimFailedIfCurrent(error, expectedPersonGeneration: startIdentity.personGeneration)
            throw error
        }

        activeRedemptionCount += 1
        defer { finishActiveRedemption() }

        let startDistinctId = startIdentity.distinctId
        guard !startDistinctId.isEmpty, startDistinctId.utf8.count <= 2048 else {
            let error = WebFunnelError(
                code: "invalid_request",
                message: "Active distinctId is invalid for claim redemption.",
                isRetryable: false
            )
            await notifyClaimFailedIfCurrent(error, expectedPersonGeneration: startIdentity.personGeneration)
            throw error
        }
        let initialInstall = await syncCoordinator.installState()
        guard !initialInstall.isTombstoned else {
            let error = WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before redeeming a web claim.",
                statusCode: 410,
                isRetryable: false
            )
            await notifyClaimFailedIfCurrent(error, expectedPersonGeneration: startIdentity.personGeneration)
            throw error
        }
        let startInstallId = initialInstall.installId

        let result: WebClaimRedemptionResult
        do {
            // Flush `/v1/sync` first so this mobile install and active `distinct_id` exist in Device
            // (and any pending `identify()` transition is already persisted server-side).
            _ = try await syncBeforeWebCall(
                expectedIdentity: startIdentity,
                expectedInstallId: startInstallId,
                forceFullSync: false
            )

            var attempt = 0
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
        } catch let error as WebFunnelError {
            await notifyClaimFailedIfCurrent(
                error,
                expectedPersonGeneration: startIdentity.personGeneration,
                expectedInstallId: startInstallId
            )
            throw error
        }

        // An explicit session ID is authoritative: never clear a newer pending session via
        // experience-ID fallback when a delayed return names a different session.
        let explicitSessionId = result.sessionId ?? reconcilingSessionId
        let matchedPending = pendingSession.flatMap { pending -> PendingWebSession? in
            if let explicitSessionId {
                return pending.sessionId == explicitSessionId ? pending : nil
            }
            if pending.hasWaitingExperience,
               pending.personGeneration == startIdentity.personGeneration,
               pending.installId == startInstallId,
               let authoredId = result.authoredExperienceId,
               (pending.authoredExperienceId == authoredId || pending.experienceId == authoredId) {
                return pending
            }
            return nil
        }
        if let matchedPending, pendingSession?.sessionId == matchedPending.sessionId {
            pendingSession = nil
        }

        // Refresh full account facts & `$web_handoff` properties via a non-coalescing post-commit
        // `/v1/sync`. The single-use claim token is already spent server-side, so a transient
        // refresh failure must not discard `result`, and superseded identities must not fire
        // delegate callbacks or resume an Experience for a different customer.
        let postCommitInstall = await syncCoordinator.installState()
        let stillSameCustomer = !isStopped
            && identity.snapshot().personGeneration == startIdentity.personGeneration
            && postCommitInstall.installId == startInstallId
            && !postCommitInstall.isTombstoned

        if stillSameCustomer {
            do {
                _ = try await features.refreshFeatures(forceFullSync: true)
            } catch is CancellationError {
                // Keep post-commit refresh cancellation non-fatal for the already-redeemed result.
            } catch {
                LogWarning("Post-claim feature refresh failed; background sync will reconcile: \(error)")
            }

            let postRefreshInstall = await syncCoordinator.installState()
            let stillSameAfterRefresh = !isStopped
                && identity.snapshot().personGeneration == startIdentity.personGeneration
                && postRefreshInstall.installId == startInstallId
                && !postRefreshInstall.isTombstoned

            if stillSameAfterRefresh {
                let effectiveSessionId = result.sessionId ?? reconcilingSessionId ?? matchedPending?.sessionId
                let shouldDispatchRunner = result.cancelled
                    || (result.returnRoute.map { !$0.isEmpty } ?? false)
                    || (matchedPending?.hasWaitingExperience == true)
                if shouldDispatchRunner {
                    let webReturn = PrimerWebSurfaceReturn(
                        sessionId: effectiveSessionId,
                        authoredExperienceId: result.authoredExperienceId ?? matchedPending?.authoredExperienceId,
                        experienceId: result.webContext?.experienceId ?? matchedPending?.experienceId,
                        returnRoute: result.returnRoute,
                        returnParams: result.returnParams ?? [:],
                        returnMode: result.returnMode ?? .replace,
                        persistedState: result.persistedState ?? [:],
                        cancelled: result.cancelled,
                        person: startIdentity.personGeneration
                    )
                    await onWebSessionReturn(webReturn)
                }

                await onClaimRedeemed(result, startIdentity.personGeneration)
            }
        }

        return result
    }

    // MARK: - App-to-Web Surface Sessions

    /// Ensures the mobile install is synced with Device and pre-stages a Web Surface Session.
    func prepareWebSession(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebSession {
        try await prepareWebSessionInternal(
            request,
            expectedPersonGeneration: expectedPersonGeneration,
            cachePrestaged: true
        )
    }

    private func prepareWebSessionInternal(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64?,
        cachePrestaged: Bool
    ) async throws -> WebSession {
        guard !isStopped else { throw CancellationError() }
        let normalized = try validateWebSessionRequest(request)

        let startIdentity = identity.snapshot()
        if let expectedPersonGeneration, startIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }
        let startDistinctId = startIdentity.distinctId
        guard !startDistinctId.isEmpty, startDistinctId.count <= 200 else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "Web session preparation requires a distinctId between 1 and 200 characters.",
                isRetryable: false
            )
        }
        let initialInstall = await syncCoordinator.installState()
        guard !initialInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before starting a web session.",
                statusCode: 410,
                isRetryable: false
            )
        }
        let startInstallId = initialInstall.installId

        // Ensure the mobile install row exists on Device before opening `/s/<sessionToken>`.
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

        let rawSession = try await api.prepareWebSession(
            request: normalized,
            installId: startInstallId,
            distinctId: startDistinctId
        )

        try verifyPinnedIdentity(
            expectedIdentity: startIdentity,
            expectedInstallId: startInstallId,
            currentInstall: await syncCoordinator.installState()
        )

        let scope = WebSessionScope(
            coreInstanceId: coreInstanceId,
            installId: startInstallId,
            distinctId: startDistinctId,
            personGeneration: startIdentity.personGeneration
        )
        let session = WebSession(
            sessionId: rawSession.sessionId,
            sessionUrl: rawSession.sessionUrl,
            expiresAt: rawSession.expiresAt,
            precreatedStripeSessionId: rawSession.precreatedStripeSessionId,
            preparedScope: scope
        )

        if cachePrestaged {
            storePrestagedSession(request: normalized, scope: scope, session: session)
        }

        return session
    }

    /// Opens a prepared Web Surface Session in the external browser and arms foreground
    /// status reconciliation upon return.
    func openWebSession(
        _ session: WebSession,
        expectedPersonGeneration: UInt64? = nil,
        requestContext: WebSessionRequest? = nil,
        fromExperience: Bool = false,
        onSessionReady: (@Sendable (String) async -> Void)? = nil
    ) async throws {
        guard !isStopped else { throw CancellationError() }
        guard WebClaimURLParser.isSafeWebDestination(session.sessionUrl) else {
            throw WebFunnelError(
                code: "invalid_url",
                message: "Web session URL must use https.",
                isRetryable: false
            )
        }

        let currentInstall = await syncCoordinator.installState()
        let snapshot = await syncCoordinator.currentState()
        guard !isStopped, !Task.isCancelled else { throw CancellationError() }
        guard !currentInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before opening a web session.",
                statusCode: 410,
                isRetryable: false
            )
        }

        // Re-read live identity after asynchronous store reads so an account switch during
        // suspension can never launch a previous customer's session URL.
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
                    code: "web_session_identity_mismatch",
                    message: "Web session belongs to a different account or install; prepare a fresh session.",
                    isRetryable: false
                )
            }
        }

        let adjustedNow = snapshot.adjustedNow(localNow: dateProvider.now())
        guard session.expiresAt > adjustedNow else {
            throw WebFunnelError(
                code: "web_session_expired",
                message: "Web session has expired; prepare a fresh session.",
                statusCode: 410,
                isRetryable: false
            )
        }

        guard !isStopped, !Task.isCancelled else { throw CancellationError() }

        // Ensure a single-use session URL is never reused from the pre-stage cache.
        preStagedSessions.removeAll { $0.session.sessionId == session.sessionId }

        let superseded = pendingSession
        let reconcileUntil = max(
            session.expiresAt,
            adjustedNow.addingTimeInterval(Self.sessionReconciliationLifetime)
        )
        pendingSession = PendingWebSession(
            sessionId: session.sessionId,
            authoredExperienceId: requestContext?.authoredExperienceId,
            experienceId: requestContext?.experienceId,
            targetRoute: requestContext?.targetRoute,
            reconcileUntil: reconcileUntil,
            installId: currentInstall.installId,
            personGeneration: liveIdentity.personGeneration,
            hasWaitingExperience: fromExperience
        )

        if let superseded,
           superseded.sessionId != session.sessionId,
           superseded.hasWaitingExperience,
           superseded.personGeneration == liveIdentity.personGeneration {
            await onWebSessionReturn(
                PrimerWebSurfaceReturn(
                    sessionId: superseded.sessionId,
                    authoredExperienceId: superseded.authoredExperienceId,
                    experienceId: superseded.experienceId,
                    returnRoute: nil,
                    returnParams: [:],
                    returnMode: .replace,
                    persistedState: [:],
                    cancelled: true,
                    person: superseded.personGeneration
                )
            )
            // Revalidate ownership, identity, install, and lifecycle state after awaiting the
            // runner cancellation so a concurrent switch, shutdown, or newer open cannot launch
            // a stale browser URL.
            let postCancelInstall = await syncCoordinator.installState()
            let postCancelIdentity = identity.snapshot()
            let stillValidAfterCancel = !isStopped
                && !Task.isCancelled
                && !postCancelInstall.isTombstoned
                && postCancelInstall.installId == currentInstall.installId
                && postCancelIdentity.personGeneration == liveIdentity.personGeneration
                && postCancelIdentity.distinctId == liveIdentity.distinctId
                && pendingSession?.sessionId == session.sessionId
            guard stillValidAfterCancel else {
                if pendingSession?.sessionId == session.sessionId {
                    pendingSession = nil
                }
                throw CancellationError()
            }
        }

        if let onSessionReady {
            await onSessionReady(session.sessionId)
            let postReadyInstall = await syncCoordinator.installState()
            let postReadyIdentity = identity.snapshot()
            let stillValidAfterReady = !isStopped
                && !Task.isCancelled
                && !postReadyInstall.isTombstoned
                && postReadyInstall.installId == currentInstall.installId
                && postReadyIdentity.personGeneration == liveIdentity.personGeneration
                && postReadyIdentity.distinctId == liveIdentity.distinctId
                && pendingSession?.sessionId == session.sessionId
            guard stillValidAfterReady else {
                if pendingSession?.sessionId == session.sessionId {
                    pendingSession = nil
                }
                throw CancellationError()
            }
        }

        let opened = await openURL(session.sessionUrl)
        if !opened {
            if pendingSession?.sessionId == session.sessionId {
                pendingSession = nil
            }
            throw WebFunnelError(
                code: "browser_launch_failed",
                message: "Unable to open the web session URL in the system browser.",
                isRetryable: false
            )
        }
    }

    /// Consumes a matching pre-staged `WebSession` when available and unexpired, or prepares a
    /// fresh session via `POST /v1/web/sessions/prepare`, then opens it in the external browser.
    func openWebSession(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64? = nil,
        fromExperience: Bool = false,
        onSessionReady: (@Sendable (String) async -> Void)? = nil
    ) async throws -> WebSession {
        guard !isStopped else { throw CancellationError() }
        let normalized = try validateWebSessionRequest(request)

        let currentInstall = await syncCoordinator.installState()
        let snapshot = await syncCoordinator.currentState()
        let liveIdentity = identity.snapshot()
        if let expectedPersonGeneration, liveIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }

        let currentScope = WebSessionScope(
            coreInstanceId: coreInstanceId,
            installId: currentInstall.installId,
            distinctId: liveIdentity.distinctId,
            personGeneration: liveIdentity.personGeneration
        )
        let adjustedNow = snapshot.adjustedNow(localNow: dateProvider.now())

        let session: WebSession
        if let cached = takePrestagedSession(
            matching: normalized,
            scope: currentScope,
            adjustedNow: adjustedNow
        ) {
            session = cached
        } else {
            session = try await prepareWebSessionInternal(
                normalized,
                expectedPersonGeneration: expectedPersonGeneration ?? liveIdentity.personGeneration,
                cachePrestaged: false
            )
        }

        try await openWebSession(
            session,
            expectedPersonGeneration: session.preparedScope?.personGeneration ?? expectedPersonGeneration,
            requestContext: normalized,
            fromExperience: fromExperience,
            onSessionReady: onSessionReady
        )
        return session
    }

    /// Fetches the current server-side lifecycle status for `sessionId` (`GET /v1/web/sessions/:id/status`).
    func getWebSessionStatus(
        sessionId rawSessionId: String,
        expectedPersonGeneration: UInt64? = nil
    ) async throws -> WebSessionStatus {
        guard !isStopped else { throw CancellationError() }
        let sessionId = rawSessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebClaimURLParser.isSafeSegment(sessionId) else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "sessionId must be 1 to 128 ASCII letters, digits, hyphens, or underscores.",
                isRetryable: false
            )
        }

        let startIdentity = identity.snapshot()
        if let expectedPersonGeneration, startIdentity.personGeneration != expectedPersonGeneration {
            throw CancellationError()
        }
        let initialInstall = await syncCoordinator.installState()
        guard !initialInstall.isTombstoned else {
            throw WebFunnelError(
                code: "install_tombstoned",
                message: "Install has been reset or erased; call reset() before checking web session status.",
                statusCode: 410,
                isRetryable: false
            )
        }

        let status = try await api.getWebSessionStatus(
            sessionId: sessionId,
            distinctId: startIdentity.distinctId
        )

        try verifyPinnedIdentity(
            expectedIdentity: startIdentity,
            expectedInstallId: initialInstall.installId,
            currentInstall: await syncCoordinator.installState()
        )
        return status
    }

    // MARK: - Foreground Reconciliation

    /// Schedules foreground web session reconciliation off the FIFO facade admission queue so
    /// slow or offline browser returns never stall identity changes, cached reads, or return links.
    func scheduleForegroundReconciliation() {
        guard !isStopped, pendingSession != nil else { return }
        reconciliationTask?.cancel()
        reconciliationTask = Task { [weak self] in
            await self?.reconcilePendingWebSession(waitForGrace: true)
        }
    }

    /// Polls `GET /v1/web/sessions/:id/status` for the active pending web session, redeems any
    /// issued `claimToken`, refreshes features, and resumes or cancels any waiting native Experience.
    func reconcilePendingWebSession(waitForGrace: Bool = false) async {
        guard !isStopped, let initialPending = pendingSession else { return }

        if waitForGrace && activeRedemptionCount == 0 && foregroundSessionGraceDelay > 0 {
            do {
                try await sleepProvider.sleep(for: foregroundSessionGraceDelay)
            } catch is CancellationError {
                return
            } catch {
                // Proceed to status reconciliation if sleep fails.
            }
        }
        while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
            await waitForActiveRedemptions()
        }
        guard !isStopped, !Task.isCancelled else { return }

        guard let pending = pendingSession, pending.sessionId == initialPending.sessionId else {
            return
        }

        let currentInstall = await syncCoordinator.installState()
        let currentSnapshot = await syncCoordinator.currentState()
        let currentIdentity = identity.snapshot()
        let adjustedNow = currentSnapshot.adjustedNow(localNow: dateProvider.now())

        if isStopped
            || currentInstall.isTombstoned
            || pending.installId != currentInstall.installId
            || pending.personGeneration != currentIdentity.personGeneration {
            if pendingSession?.sessionId == pending.sessionId {
                pendingSession = nil
            }
            return
        }

        if pending.reconcileUntil <= adjustedNow {
            if pendingSession?.sessionId == pending.sessionId {
                pendingSession = nil
            }
            if pending.hasWaitingExperience {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: nil,
                        returnParams: [:],
                        returnMode: .replace,
                        persistedState: [:],
                        cancelled: true,
                        person: pending.personGeneration
                    )
                )
            }
            return
        }

        let status: WebSessionStatus
        do {
            status = try await fetchStatusWithBoundedRetry(for: pending, distinctId: currentIdentity.distinctId)
        } catch is CancellationError {
            return
        } catch let error as WebFunnelError where error.statusCode == 404 {
            while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                await waitForActiveRedemptions()
            }
            guard !isStopped, !Task.isCancelled else { return }
            guard let stillPending = pendingSession, stillPending.sessionId == pending.sessionId else {
                return
            }
            pendingSession = nil
            if stillPending.hasWaitingExperience {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: nil,
                        returnParams: [:],
                        returnMode: .replace,
                        persistedState: [:],
                        cancelled: true,
                        person: pending.personGeneration
                    )
                )
            }
            return
        } catch {
            LogDebug("Foreground web session status check failed: \(error)")
            while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                await waitForActiveRedemptions()
            }
            guard !isStopped, !Task.isCancelled else { return }
            let latestInstall = await syncCoordinator.installState()
            let latestIdentity = identity.snapshot()
            // Re-read pending session AFTER every suspension so a concurrent open or redemption
            // is never overwritten or resurrected.
            guard !isStopped,
                  !Task.isCancelled,
                  !latestInstall.isTombstoned,
                  latestInstall.installId == pending.installId,
                  latestIdentity.personGeneration == pending.personGeneration,
                  var stillPending = pendingSession,
                  stillPending.sessionId == pending.sessionId,
                  stillPending.hasWaitingExperience
            else {
                return
            }
            // Unblock the waiting native experience while retaining passive `pendingSession`
            // tracking until `reconcileUntil` so a later foreground can still settle.
            stillPending.hasWaitingExperience = false
            pendingSession = stillPending
            await onWebSessionReturn(
                PrimerWebSurfaceReturn(
                    sessionId: pending.sessionId,
                    authoredExperienceId: pending.authoredExperienceId,
                    experienceId: pending.experienceId,
                    returnRoute: nil,
                    returnParams: [:],
                    returnMode: .replace,
                    persistedState: [:],
                    cancelled: true,
                    person: pending.personGeneration
                )
            )
            return
        }

        // Wait for any Universal Link redemption that started while the status request was in flight
        // before deciding whether `pendingSession` still needs settlement.
        while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
            await waitForActiveRedemptions()
        }
        guard !isStopped, !Task.isCancelled else { return }
        guard let stillPending = pendingSession, stillPending.sessionId == pending.sessionId else {
            return
        }
        let postStatusInstall = await syncCoordinator.installState()
        let postStatusIdentity = identity.snapshot()
        guard !postStatusInstall.isTombstoned,
              postStatusInstall.installId == pending.installId,
              postStatusIdentity.personGeneration == pending.personGeneration
        else {
            pendingSession = nil
            return
        }

        // Redeem any minted claim token first (covers `.completed`, `.cancelled` with claim,
        // and `.expired` within the server's paid-recovery window).
        if let claimToken = status.claimToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !claimToken.isEmpty {
            do {
                _ = try await redeemClaimInternal(
                    token: claimToken,
                    expectedPersonGeneration: pending.personGeneration,
                    reconcilingSessionId: pending.sessionId
                )
                return
            } catch is CancellationError {
                return
            } catch let error as WebFunnelError {
                if error.isRetryable {
                    LogDebug("Foreground web session claim redemption deferred (\(error.code, privacy: .publicValue))")
                    while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                        await waitForActiveRedemptions()
                    }
                    guard !isStopped, !Task.isCancelled else { return }
                    let latestInstall = await syncCoordinator.installState()
                    let latestIdentity = identity.snapshot()
                    // Release the waiting native screen after retry exhaustion while keeping
                    // passive `pendingSession` tracking alive so a future foreground can retry.
                    guard !isStopped,
                          !Task.isCancelled,
                          !latestInstall.isTombstoned,
                          latestInstall.installId == pending.installId,
                          latestIdentity.personGeneration == pending.personGeneration,
                          var stillOwned = pendingSession,
                          stillOwned.sessionId == pending.sessionId,
                          stillOwned.hasWaitingExperience
                    else {
                        return
                    }
                    stillOwned.hasWaitingExperience = false
                    pendingSession = stillOwned
                    await onWebSessionReturn(
                        PrimerWebSurfaceReturn(
                            sessionId: pending.sessionId,
                            authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                            experienceId: pending.experienceId,
                            returnRoute: nil,
                            returnParams: [:],
                            returnMode: .replace,
                            persistedState: [:],
                            cancelled: true,
                            person: pending.personGeneration
                        )
                    )
                    return
                }
                while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                    await waitForActiveRedemptions()
                }
                guard !isStopped, !Task.isCancelled else { return }
                // If another redemption already cleared `pendingSession` and settled the runner,
                // do not fire a duplicate return callback. Otherwise settle our owned wait now.
                guard let stillOwned = pendingSession, stillOwned.sessionId == pending.sessionId else {
                    return
                }
                pendingSession = nil
                guard stillOwned.hasWaitingExperience else { return }
                if status.status == .completed {
                    do {
                        _ = try await features.refreshFeatures(forceFullSync: true)
                    } catch {
                        LogDebug("Post-reconcile feature refresh failed: \(error)")
                    }
                    let latestInstall = await syncCoordinator.installState()
                    guard !isStopped,
                          !latestInstall.isTombstoned,
                          latestInstall.installId == pending.installId,
                          identity.snapshot().personGeneration == pending.personGeneration
                    else {
                        return
                    }
                    let hasRoute = status.returnRoute.map { !$0.isEmpty } ?? false
                    await onWebSessionReturn(
                        PrimerWebSurfaceReturn(
                            sessionId: pending.sessionId,
                            authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                            experienceId: pending.experienceId,
                            returnRoute: hasRoute ? status.returnRoute : nil,
                            returnParams: hasRoute ? (status.returnParams ?? [:]) : [:],
                            returnMode: status.returnMode ?? .replace,
                            persistedState: hasRoute ? (status.persistedState ?? [:]) : [:],
                            cancelled: !hasRoute,
                            person: pending.personGeneration
                        )
                    )
                } else {
                    await onWebSessionReturn(
                        PrimerWebSurfaceReturn(
                            sessionId: pending.sessionId,
                            authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                            experienceId: pending.experienceId,
                            returnRoute: nil,
                            returnParams: [:],
                            returnMode: .replace,
                            persistedState: [:],
                            cancelled: true,
                            person: pending.personGeneration
                        )
                    )
                }
                return
            } catch {
                LogDebug("Foreground web session claim redemption failed: \(error)")
                return
            }
        }

        switch status.status {
        case .completed:
            if pendingSession?.sessionId == pending.sessionId {
                pendingSession = nil
            }
            do {
                _ = try await features.refreshFeatures(forceFullSync: true)
            } catch {
                LogDebug("Foreground completed web session feature refresh failed: \(error)")
            }
            let afterRefreshInstall = await syncCoordinator.installState()
            guard !isStopped,
                  !afterRefreshInstall.isTombstoned,
                  afterRefreshInstall.installId == pending.installId,
                  identity.snapshot().personGeneration == pending.personGeneration
            else {
                return
            }
            if let returnRoute = status.returnRoute, !returnRoute.isEmpty {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: returnRoute,
                        returnParams: status.returnParams ?? [:],
                        returnMode: status.returnMode ?? .replace,
                        persistedState: status.persistedState ?? [:],
                        cancelled: false,
                        person: pending.personGeneration
                    )
                )
            } else if stillPending.hasWaitingExperience {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: nil,
                        returnParams: [:],
                        returnMode: .replace,
                        persistedState: [:],
                        cancelled: true,
                        person: pending.personGeneration
                    )
                )
            }

        case .cancelled, .expired:
            if pendingSession?.sessionId == pending.sessionId {
                pendingSession = nil
            }
            if stillPending.hasWaitingExperience {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: nil,
                        returnParams: [:],
                        returnMode: .replace,
                        persistedState: [:],
                        cancelled: true,
                        person: pending.personGeneration
                    )
                )
            }

        case .prepared, .opened:
            let refreshedNow = (await syncCoordinator.currentState()).adjustedNow(localNow: dateProvider.now())
            if status.expiresAt <= refreshedNow {
                if pendingSession?.sessionId == pending.sessionId {
                    pendingSession = nil
                }
            } else if var current = pendingSession, current.sessionId == pending.sessionId {
                current.hasWaitingExperience = false
                pendingSession = current
            }
            // User returned manually from Safari without completing: unlock any waiting native
            // Experience cleanly while retaining passive tracking until `reconcileUntil` so a
            // later completion in Safari still reconciles on subsequent foreground return.
            if stillPending.hasWaitingExperience {
                await onWebSessionReturn(
                    PrimerWebSurfaceReturn(
                        sessionId: pending.sessionId,
                        authoredExperienceId: status.authoredExperienceId ?? pending.authoredExperienceId,
                        experienceId: pending.experienceId,
                        returnRoute: nil,
                        returnParams: [:],
                        returnMode: .replace,
                        persistedState: [:],
                        cancelled: true,
                        person: pending.personGeneration
                    )
                )
            }
        }
    }

    private func fetchStatusWithBoundedRetry(
        for pending: PendingWebSession,
        distinctId: String
    ) async throws -> WebSessionStatus {
        do {
            return try await api.getWebSessionStatus(
                sessionId: pending.sessionId,
                distinctId: distinctId
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WebFunnelError where error.statusCode == 404 {
            throw error
        } catch {
            guard pending.hasWaitingExperience else { throw error }
            if activeRedemptionCount == 0 && foregroundSessionRetryDelay > 0 {
                try await sleepProvider.sleep(for: foregroundSessionRetryDelay)
            }
            while activeRedemptionCount > 0 && !isStopped && !Task.isCancelled {
                await waitForActiveRedemptions()
            }
            guard !isStopped, !Task.isCancelled else { throw CancellationError() }
            guard let stillPending = pendingSession, stillPending.sessionId == pending.sessionId else {
                throw CancellationError()
            }
            return try await api.getWebSessionStatus(
                sessionId: stillPending.sessionId,
                distinctId: distinctId
            )
        }
    }

    func handleIdentityChanged() async {
        let pendingToCancel = pendingSession
        pendingSession = nil
        preStagedSessions.removeAll()
        reconciliationTask?.cancel()
        reconciliationTask = nil
        resumeAllRedemptionIdleWaiters()

        // Release any active native web wait (for example when an anonymous user signs in while
        // preserving `personGeneration` and keeping existing records mounted in `PrimerHost`).
        if let pendingToCancel, pendingToCancel.hasWaitingExperience {
            await onWebSessionReturn(
                PrimerWebSurfaceReturn(
                    sessionId: pendingToCancel.sessionId,
                    authoredExperienceId: pendingToCancel.authoredExperienceId,
                    experienceId: pendingToCancel.experienceId,
                    returnRoute: nil,
                    returnParams: [:],
                    returnMode: .replace,
                    persistedState: [:],
                    cancelled: true,
                    person: pendingToCancel.personGeneration
                )
            )
        }
    }

    func stop() {
        isStopped = true
        pendingSession = nil
        preStagedSessions.removeAll()
        reconciliationTask?.cancel()
        reconciliationTask = nil
        resumeAllRedemptionIdleWaiters()
    }

    // MARK: - Pre-stage Cache

    private func storePrestagedSession(
        request: WebSessionRequest,
        scope: WebSessionScope,
        session: WebSession
    ) {
        preStagedSessions.removeAll { entry in
            (entry.request == request && entry.scope == scope)
                || entry.session.sessionId == session.sessionId
        }
        preStagedSessions.append(PrestageEntry(request: request, scope: scope, session: session))
        if preStagedSessions.count > Self.maxPrestageCacheSize {
            preStagedSessions.removeFirst(preStagedSessions.count - Self.maxPrestageCacheSize)
        }
    }

    private func takePrestagedSession(
        matching request: WebSessionRequest,
        scope: WebSessionScope,
        adjustedNow: Date
    ) -> WebSession? {
        let minExpiry = adjustedNow.addingTimeInterval(Self.minPrestageRemainingLifetime)
        preStagedSessions.removeAll { $0.session.expiresAt <= adjustedNow }
        guard let index = preStagedSessions.firstIndex(where: { entry in
            entry.request == request
                && entry.scope == scope
                && entry.session.expiresAt > minExpiry
        }) else {
            return nil
        }
        return preStagedSessions.remove(at: index).session
    }

    // MARK: - Active Redemption Tracking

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

    private func notifyClaimFailedIfCurrent(
        _ error: WebFunnelError,
        expectedPersonGeneration: UInt64,
        expectedInstallId: UUID? = nil
    ) async {
        guard !isStopped,
              identity.snapshot().personGeneration == expectedPersonGeneration
        else {
            return
        }
        if let expectedInstallId {
            let install = await syncCoordinator.installState()
            guard !install.isTombstoned, install.installId == expectedInstallId else {
                return
            }
        }
        await onClaimFailed(error, expectedPersonGeneration)
    }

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
        case .previewSessionEnded(let reason, let message):
            return WebFunnelError(
                code: "preview_session_ended",
                message: message.isEmpty ? reason.displayMessage : message,
                statusCode: 410,
                isRetryable: false
            )
        case .previewOverrideDisabled(let message):
            return WebFunnelError(
                code: "preview_override_disabled",
                message: message,
                statusCode: 403,
                isRetryable: false
            )
        case .previewSessionRequired(let message):
            return WebFunnelError(
                code: "preview_session_required",
                message: message,
                statusCode: 403,
                isRetryable: false
            )
        case .draftBuildRequired(let message):
            return WebFunnelError(
                code: "draft_build_required",
                message: message,
                statusCode: 409,
                isRetryable: false
            )
        case .unauthorized(let message):
            return WebFunnelError(
                code: "unauthorized",
                message: message,
                statusCode: 401,
                isRetryable: false
            )
        case .signedInCustomerRequired(let message):
            return WebFunnelError(
                code: "signed_in_customer_required",
                message: message,
                statusCode: 401,
                isRetryable: false
            )
        case .identityProofRequired(let message):
            return WebFunnelError(
                code: "identity_proof_required",
                message: message,
                statusCode: 401,
                isRetryable: false
            )
        case .invalidIdentityProof(let message):
            return WebFunnelError(
                code: "invalid_identity_proof",
                message: message,
                statusCode: 401,
                isRetryable: false
            )
        case .customDataAccessDenied(let message):
            return WebFunnelError(
                code: "sdk_custom_record_access_denied",
                message: message,
                statusCode: 403,
                isRetryable: false
            )
        case .draftSnapshotUnavailable(let retryAfter, let message):
            return WebFunnelError(
                code: "draft_snapshot_sdk_custom_data_unavailable",
                message: message,
                statusCode: 503,
                retryAfter: retryAfter,
                isRetryable: true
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

    private func validateWebSessionRequest(_ request: WebSessionRequest) throws -> WebSessionRequest {
        let authoredExperienceId: String? = try normalizeOptionalSafeSegment(
            request.authoredExperienceId,
            field: "authoredExperienceId"
        )
        let experienceId: String? = try normalizeOptionalSafeSegment(
            request.experienceId,
            field: "experienceId"
        )
        let experienceVersionId: String? = try normalizeOptionalSafeSegment(
            request.experienceVersionId,
            field: "experienceVersionId"
        )

        let targetRoute: String?
        if let rawRoute = request.targetRoute {
            let trimmed = rawRoute.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 256 else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "targetRoute must be 1 to 256 characters when provided.",
                    isRetryable: false
                )
            }
            targetRoute = trimmed
        } else {
            targetRoute = nil
        }

        let productId: String?
        if let rawProduct = request.productId {
            let trimmed = rawProduct.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 256 else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "productId must be 1 to 256 characters when provided.",
                    isRetryable: false
                )
            }
            productId = trimmed
        } else {
            productId = nil
        }

        guard targetRoute != nil || productId != nil else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "Either targetRoute or productId is required.",
                isRetryable: false
            )
        }
        if targetRoute != nil && authoredExperienceId == nil && experienceId == nil {
            throw WebFunnelError(
                code: "invalid_request",
                message: "authoredExperienceId or experienceId is required when targetRoute is specified.",
                isRetryable: false
            )
        }

        let targetParams: [String: String]?
        if let rawParams = request.targetParams, !rawParams.isEmpty {
            for (key, value) in rawParams {
                guard !key.isEmpty, value.count <= 500 else {
                    throw WebFunnelError(
                        code: "invalid_request",
                        message: "targetParams values must be at most 500 characters.",
                        isRetryable: false
                    )
                }
            }
            targetParams = rawParams
        } else {
            targetParams = nil
        }

        let targetQuery: String?
        if let rawQuery = request.targetQuery {
            guard rawQuery.count <= 2048 else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "targetQuery must be at most 2048 characters.",
                    isRetryable: false
                )
            }
            targetQuery = rawQuery.isEmpty ? nil : rawQuery
        } else {
            targetQuery = nil
        }

        let persistedState: [String: WebJSONValue]?
        if let rawState = request.persistedState, !rawState.isEmpty {
            guard rawState.values.allSatisfy(\.isValidJSON) else {
                throw WebFunnelError(
                    code: "invalid_request",
                    message: "persistedState contains a non-finite number.",
                    isRetryable: false
                )
            }
            persistedState = rawState
        } else {
            persistedState = nil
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

        return WebSessionRequest(
            authoredExperienceId: authoredExperienceId,
            experienceId: experienceId,
            experienceVersionId: experienceVersionId,
            targetRoute: targetRoute,
            targetParams: targetParams,
            targetQuery: targetQuery,
            persistedState: persistedState,
            productId: productId,
            locale: locale,
            customerEmail: customerEmail
        )
    }

    private func normalizeOptionalSafeSegment(
        _ raw: String?,
        field: String
    ) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebClaimURLParser.isSafeSegment(trimmed) else {
            throw WebFunnelError(
                code: "invalid_request",
                message: "\(field) must be 1 to 128 ASCII letters, digits, hyphens, or underscores.",
                isRetryable: false
            )
        }
        return trimmed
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
