import Foundation

/// Main entry point for the Nuxie iOS SDK.
public final class NuxieSDK: @unchecked Sendable {

    // MARK: - Singleton & Version

    public static let shared = NuxieSDK()

    public var version: String { SDKVersion.current }

    // MARK: - Reactive Feature Store & Delegate

    /// Observable feature access store for SwiftUI (`@NuxieFeature`, `NuxieFeatureGate`, `@ObservedObject`).
    public let features = FeatureInfo()

    /// Delegate receiving feature access changes and app action requests on MainActor.
    public weak var delegate: NuxieDelegate? {
        get { delegateLock.withLock { _delegate } }
        set { delegateLock.withLock { _delegate = newValue } }
    }

    // MARK: - Internal Lifecycle State

    private let lock = NSLock()
    private let identityAdmissionLock = NSLock()
    private let delegateLock = NSLock()
    private weak var _delegate: NuxieDelegate?
    private var core: NuxieCore?
    private var isSettingUp: Bool = false
    private var isShuttingDown: Bool = false

    public var isSetup: Bool {
        lock.withLock { core != nil }
    }

    internal var activeNuxExperiences: (any PrimerExperienceRunner)? {
        lock.withLock { core?.nuxExperiences }
    }

    private init() {
        Task { @MainActor [weak self] in
            self?.installFeatureDelegateBridge()
        }
    }

    @MainActor
    private func installFeatureDelegateBridge() {
        features.onFeatureChange = { [weak self] featureId, oldValue, newValue in
            guard let self else { return }
            self.delegate?.featureAccessDidChange(featureId, from: oldValue, to: newValue)
        }
    }

    // MARK: - Setup & Shutdown

    /// Initializes the Nuxie SDK with `configuration`.
    ///
    /// Hydrates cached `facts` and `published` publications synchronously from `sync.db`
    /// before starting background foreground presence (`GET /v1/wait` + `POST /v1/sync`).
    public func setup(with configuration: NuxieConfiguration) throws {
        try setup(with: configuration, overrides: .init())
    }

    internal func setup(
        with configuration: NuxieConfiguration,
        overrides: NuxieCoreOverrides
    ) throws {
        let trimmedKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NuxieError.invalidConfiguration("API key cannot be empty")
        }

        if configuration.testStoreEnabled {
            #if !os(iOS)
            throw NuxieError.invalidConfiguration("testStoreEnabled is supported only on iOS")
            #else
            let isDebug = overrides.debugBuild ?? NuxieBuild.isDebug
            guard isDebug else {
                throw NuxieError.invalidConfiguration("testStoreEnabled is allowed only in Debug builds")
            }
            guard trimmedKey.hasPrefix("pk_test_") else {
                throw NuxieError.invalidConfiguration("testStoreEnabled requires a pk_test_ API key")
            }
            #endif
        }

        if configuration.experiencesEnabled, configuration.environment != .production {
            let isDebug = overrides.debugBuild ?? NuxieBuild.isDebug
            guard isDebug, !PrimerTrustRoots.keys(for: configuration.environment).isEmpty else {
                throw NuxieError.invalidConfiguration(
                    "Published Nux Experiences in \(configuration.environment.rawValue) environment are allowed only in Debug builds; set experiencesEnabled = false or use .production in Release builds"
                )
            }
        }

        // Reserve setup before constructing NuxieCore or touching shared FeatureInfo / Nux runner.
        let alreadyActive: Bool = lock.withLock {
            if core != nil || isSettingUp || isShuttingDown {
                return true
            }
            isSettingUp = true
            return false
        }
        if alreadyActive {
            LogWarning("NuxieSDK is already configured; ignoring duplicate setup(with:) call")
            return
        }

        do {
            let snapshot = NuxieSetupConfiguration(from: configuration)

            NuxieLogger.shared.configure(
                logLevel: snapshot.logLevel,
                enableConsoleLogging: snapshot.enableConsoleLogging,
                redactSensitiveData: snapshot.redactSensitiveData
            )

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    installFeatureDelegateBridge()
                }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        installFeatureDelegateBridge()
                    }
                }
            }

            let coreInstanceId = UUID()
            let newCore = try NuxieCore(
                instanceId: coreInstanceId,
                configuration: snapshot,
                featureInfo: features,
                overrides: overrides,
                onWebClaimRedeemed: { [weak self] result, expectedPersonGeneration in
                    guard let sdk = self else { return }
                    await MainActor.run {
                        let isSameCoreAndPerson = sdk.lock.withLock {
                            guard let active = sdk.core, active.instanceId == coreInstanceId else {
                                return false
                            }
                            return active.identity.snapshot().personGeneration == expectedPersonGeneration
                        }
                        guard isSameCoreAndPerson else { return }
                        sdk.delegate?.nuxie(sdk, didRedeemWebClaim: result)
                    }
                },
                onWebClaimFailed: { [weak self] error, expectedPersonGeneration in
                    guard let sdk = self else { return }
                    await MainActor.run {
                        let isSameCoreAndPerson = sdk.lock.withLock {
                            guard let active = sdk.core, active.instanceId == coreInstanceId else {
                                return false
                            }
                            return active.identity.snapshot().personGeneration == expectedPersonGeneration
                        }
                        guard isSameCoreAndPerson else { return }
                        sdk.delegate?.nuxie(sdk, didFailWebClaim: error)
                    }
                }
            )

            // Enqueue startup runner bootstrap on the FIFO lane before publishing `core`
            // so a concurrent `identify()` or `reset()` can never interleave ahead of it.
            newCore.start()

            lock.withLock {
                core = newCore
                isSettingUp = false
            }

            LogInfo("Nuxie SDK \(SDKVersion.current) initialized")
        } catch {
            lock.withLock {
                isSettingUp = false
            }
            throw error
        }
    }

    /// Shuts down the SDK, cancels all foreground sync/wait loops, and closes `sync.db`.
    public func shutdown() async {
        let activeCore: NuxieCore? = lock.withLock {
            guard let current = core else { return nil }
            core = nil
            isShuttingDown = true
            return current
        }
        guard let activeCore else { return }
        defer {
            lock.withLock {
                isShuttingDown = false
            }
        }
        await activeCore.shutdown()
        let info = features
        await MainActor.run {
            info.reset(identityGeneration: 0, notifyDelegate: false)
        }
    }

    // MARK: - Identity

    /// Associates this install with a known user ID and optional properties.
    public func identify(
        _ distinctId: String,
        userProperties: [String: Any]? = nil,
        userPropertiesSetOnce: [String: Any]? = nil
    ) {
        guard let activeCore = requireCore(logging: "identify") else { return }
        let trimmed = distinctId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            LogWarning("identify called with empty distinctId; ignoring")
            return
        }

        let sanitizedSet = EventSanitizer.sanitize(userProperties).mapValues(AnyCodable.init)
        let sanitizedSetOnce = EventSanitizer.sanitize(userPropertiesSetOnce).mapValues(AnyCodable.init)

        // Atomically pair the in-memory identity transition with its FIFO SQLite admission entry.
        let (changed, personChanged, idSnapshot): (Bool, Bool, IdentitySnapshot) = identityAdmissionLock.withLock {
            let result = activeCore.identity.applyIdentify(trimmed)
            activeCore.enqueueFacadeOperation {
                if result.changed, let runner = activeCore.nuxExperiences {
                    let person = result.snapshot.personGeneration
                    let admission = activeCore.nextNuxAdmission()
                    await MainActor.run { runner.personIs(person, distinctId: trimmed) }
                    if result.personChanged {
                        await runner.withdraw(admission: admission, reason: .personChanged)
                    } else {
                        await runner.withdraw(admission: admission, reason: .signedIn)
                    }
                }
                if result.changed {
                    await activeCore.webFunnel.handleIdentityChanged()
                    _ = try? await activeCore.syncCoordinator.identify(distinctId: trimmed)
                    await activeCore.features.handleIdentityChanged(
                        distinctId: trimmed,
                        identityGeneration: result.snapshot.personGeneration
                    )
                }
                if !sanitizedSet.isEmpty || !sanitizedSetOnce.isEmpty {
                    _ = try? await activeCore.syncCoordinator.setProperties(
                        set: sanitizedSet,
                        setOnce: sanitizedSetOnce,
                        expectedDistinctId: trimmed
                    )
                }
                if !activeCore.configuration.internalConfiguration.suppressBackgroundWork {
                    Task {
                        _ = try? await activeCore.syncCoordinator.sync()
                        if result.changed {
                            await activeCore.transactionObserver.handleIdentityChanged()
                        }
                    }
                }
            }
            return result
        }

        // Immediately invalidate visible FeatureInfo when switching to a different customer so
        // synchronous reads never return the previous customer's `.ready` entitlements.
        if changed {
            let gen = idSnapshot.personGeneration
            let info = features
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    info.reset(identityGeneration: gen, notifyDelegate: personChanged)
                }
            } else {
                Task { @MainActor in
                    info.reset(identityGeneration: gen, notifyDelegate: personChanged)
                }
            }
        }
    }

    /// Resets the current install, minting a fresh install UUID and anonymous ID and wiping cached state.
    public func reset() async {
        guard let activeCore = requireCore(logging: "reset") else { return }
        let freshAnon = IdentityService.generateAnonymousId()

        let (idSnapshot, completion): (IdentitySnapshot, @Sendable () async -> Void) = identityAdmissionLock.withLock {
            let snap = activeCore.identity.applyReset(newAnonymousId: freshAnon)
            let readyBox = LockedResetContinuation()
            let enqueued = activeCore.enqueueFacadeOperation {
                await activeCore.webFunnel.handleIdentityChanged()
                _ = try? await activeCore.syncCoordinator.resetInstall(newDistinctId: freshAnon)

                if let runner = activeCore.nuxExperiences {
                    let admission = activeCore.nextNuxAdmission()
                    await MainActor.run { runner.personIs(snap.personGeneration, distinctId: freshAnon) }
                    await runner.withdraw(admission: admission, reason: .personChanged)
                }

                await activeCore.features.handleIdentityChanged(
                    distinctId: freshAnon,
                    identityGeneration: snap.personGeneration
                )
                if !activeCore.configuration.internalConfiguration.suppressBackgroundWork {
                    await activeCore.syncCoordinator.startForeground()
                    await activeCore.transactionObserver.handleIdentityChanged()
                }
                readyBox.complete()
            }
            if !enqueued {
                readyBox.complete()
            }
            return (snap, { await readyBox.wait() })
        }

        let info = features
        await MainActor.run {
            info.reset(identityGeneration: idSnapshot.personGeneration, notifyDelegate: true)
        }
        await completion()
    }

    public func getDistinctId() -> String {
        guard let activeCore = lock.withLock({ core }) else { return "" }
        return activeCore.identity.getDistinctId()
    }

    public func getAnonymousId() -> String {
        guard let activeCore = lock.withLock({ core }) else { return "" }
        return activeCore.identity.getAnonymousId()
    }

    public var isIdentified: Bool {
        guard let activeCore = lock.withLock({ core }) else { return false }
        return activeCore.identity.isIdentified
    }

    // MARK: - Events & Experiences

    /// Tracks an event and offers it locally to any active Nux Experience runner.
    public func trigger(_ event: String, properties: [String: Any]? = nil) {
        guard let activeCore = requireCore(logging: "trigger") else { return }
        let trimmed = event.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            LogWarning("trigger called with empty event name; ignoring")
            return
        }

        let now = activeCore.dateProvider.now()
        let sanitized = EventSanitizer.sanitize(properties)
        let merged = activeCore.contextBuilder.buildProperties(custom: sanitized)
        let codableProps = merged.mapValues(AnyCodable.init)
        let eventId = UUID.v7().uuidString.lowercased()

        identityAdmissionLock.withLock {
            let idSnapshot = activeCore.identity.snapshot()
            let nuxEvent = PrimerEvent(name: trimmed, properties: sanitized, at: now, person: idSnapshot.personGeneration)
            activeCore.enqueueFacadeOperation {
                do {
                    _ = try await activeCore.syncCoordinator.trackEvent(
                        id: eventId,
                        name: trimmed,
                        at: now,
                        properties: codableProps,
                        expectedDistinctId: idSnapshot.distinctId
                    )
                } catch {
                    LogWarning("Failed to persist event '\(trimmed)': \(error)")
                    return
                }
                if let runner = activeCore.nuxExperiences {
                    await runner.offer(nuxEvent)
                }
            }
        }
    }

    /// Dismisses any currently presented Nux Experience.
    @MainActor
    public func dismiss() async {
        guard let activeCore = lock.withLock({ core }) else { return }
        if let runner = activeCore.nuxExperiences {
            await runner.dismiss()
        }
    }

    /// Routes an incoming deep link or URL to the currently presented Nux Experience, if any.
    @MainActor
    @discardableResult
    public func navigate(to url: URL) -> Bool {
        guard lock.withLock({ core?.configuration.experiencesEnabled == true }) else { return false }
        let address = ExperienceAddresses.address(of: url)
        guard !address.isEmpty, let taker = ExperienceAddresses.onScreen else {
            return false
        }
        return taker.navigate(to: address)
    }

    // MARK: - Web Funnels & Web Surface Sessions

    /// Returns `true` when `url` carries a Web2App or Web Surface Session return claim token
    /// (`/r/<token>`, `/funnels/<platformId>/r/<token>`, `?nuxie_claim=<token>`,
    /// `?deep_link_sub1=<token>`, or the optional `claimQueryParameter`).
    public func canHandleWebClaimURL(_ url: URL, claimQueryParameter: String? = nil) -> Bool {
        WebClaimURLParser.extractToken(from: url, claimQueryParameter: claimQueryParameter) != nil
    }

    /// Inspects an incoming Universal Link or MMP deep link and redeems any embedded Web2App or
    /// Web Surface Session return claim token.
    ///
    /// Returns `nil` when `url` does not carry a web claim token so callers can fall through to
    /// other deep-link handlers or `navigate(to:)`.
    @discardableResult
    public func handleDeepLink(
        _ url: URL,
        claimQueryParameter: String? = nil
    ) async throws -> WebClaimRedemptionResult? {
        try await handleWebClaimURL(url, claimQueryParameter: claimQueryParameter)
    }

    /// Inspects an incoming Universal Link or MMP deep link and redeems any embedded web claim
    /// token, resuming or cancelling any waiting native Experience and notifying `delegate`.
    ///
    /// Returns `nil` when `url` does not carry a web claim token.
    @discardableResult
    public func handleWebClaimURL(
        _ url: URL,
        claimQueryParameter: String? = nil
    ) async throws -> WebClaimRedemptionResult? {
        guard let token = WebClaimURLParser.extractToken(
            from: url,
            claimQueryParameter: claimQueryParameter
        ) else {
            return nil
        }
        return try await redeemWebClaim(token: token)
    }

    /// Extracts and redeems a web claim token from `url`, throwing `WebFunnelError` (`invalid_url`)
    /// if `url` does not carry a valid claim token.
    @discardableResult
    public func redeemWebClaim(
        url: URL,
        claimQueryParameter: String? = nil
    ) async throws -> WebClaimRedemptionResult {
        guard let token = WebClaimURLParser.extractToken(
            from: url,
            claimQueryParameter: claimQueryParameter
        ) else {
            throw WebFunnelError(
                code: "invalid_url",
                message: "URL does not carry a valid web claim token.",
                isRetryable: false
            )
        }
        return try await redeemWebClaim(token: token)
    }

    /// Redeems a raw Web2App or Web Surface Session return claim token (for example, forwarded from
    /// an MMP deferred deep-link callback), refreshes entitlements via `/v1/sync`, dispatches any
    /// waiting native Experience transition, and notifies `delegate`.
    @discardableResult
    public func redeemWebClaim(token: String) async throws -> WebClaimRedemptionResult {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        let initiatingGeneration = activeCore.identity.snapshot().personGeneration
        await activeCore.runFacadeOperation {}
        return try await activeCore.webFunnel.redeemClaim(
            token: token,
            expectedPersonGeneration: initiatingGeneration
        )
    }

    /// Pre-stages an App-to-Web surface session (`POST /v1/web/sessions/prepare`) for the active
    /// customer and synced install.
    public func prepareWebSession(
        _ request: WebSessionRequest
    ) async throws -> WebSession {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        let initiatingGeneration = activeCore.identity.snapshot().personGeneration
        await activeCore.runFacadeOperation {}
        return try await activeCore.webFunnel.prepareWebSession(
            request,
            expectedPersonGeneration: initiatingGeneration
        )
    }

    /// Opens a Web Surface Session in the external browser for `request` (reusing a matching
    /// pre-staged session if available, otherwise preparing a fresh session) and arms foreground
    /// status reconciliation upon return.
    @discardableResult
    public func openWebSession(
        _ request: WebSessionRequest
    ) async throws -> WebSession {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        let initiatingGeneration = activeCore.identity.snapshot().personGeneration
        await activeCore.runFacadeOperation {}
        return try await activeCore.webFunnel.openWebSession(
            request,
            expectedPersonGeneration: initiatingGeneration
        )
    }

    /// Opens an already-prepared `WebSession` in the external browser and arms foreground status
    /// reconciliation upon return.
    public func openWebSession(_ session: WebSession) async throws {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        let initiatingGeneration = activeCore.identity.snapshot().personGeneration
        await activeCore.runFacadeOperation {}
        try await activeCore.webFunnel.openWebSession(
            session,
            expectedPersonGeneration: initiatingGeneration
        )
    }

    /// Fetches the current server-side lifecycle status for `sessionId`
    /// (`GET /v1/web/sessions/:id/status`).
    public func getWebSessionStatus(sessionId: String) async throws -> WebSessionStatus {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        let initiatingGeneration = activeCore.identity.snapshot().personGeneration
        await activeCore.runFacadeOperation {}
        return try await activeCore.webFunnel.getWebSessionStatus(
            sessionId: sessionId,
            expectedPersonGeneration: initiatingGeneration
        )
    }

    /// Reconciles any pending App-to-Web surface session by polling
    /// `GET /v1/web/sessions/:id/status`, redeeming any issued claim token, and resuming or
    /// cancelling any waiting native Experience.
    public func reconcilePendingWebSession() async {
        guard let activeCore = lock.withLock({ core }) else { return }
        await activeCore.runFacadeOperation {}
        await activeCore.webFunnel.reconcilePendingWebSession(waitForGrace: false)
    }

    // MARK: - Features & Metering

    /// Checks whether the user currently has access to `featureId`.
    ///
    /// Returns in 0ms from cached `facts` when `!refresh`, `facts` are loaded, and any metered
    /// `staleAt` deadline has not passed. Otherwise refreshes from `POST /v1/sync`.
    public func hasFeature(
        _ featureId: String,
        requiredBalance: Int = 1,
        refresh: Bool = false
    ) async throws -> FeatureAccess {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        await activeCore.runFacadeOperation {}
        return try await activeCore.features.hasFeature(
            featureId,
            requiredBalance: requiredBalance,
            refresh: refresh
        )
    }

    /// Atomically spends `amount` units of metered `featureId` via `POST /v1/spend`.
    ///
    /// Supply your own stable `operation` ID to guarantee idempotent retries across network failures.
    @discardableResult
    public func spendFeature(
        _ featureId: String,
        amount: Int = 1,
        operation: String = UUID().uuidString.lowercased()
    ) async throws -> SpendResult {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        await activeCore.runFacadeOperation {}
        return try await activeCore.features.spendFeature(
            featureId,
            amount: amount,
            operation: operation
        )
    }

    /// Forces a fresh sync and returns all evaluated feature access snapshots.
    @discardableResult
    public func refreshFeatures() async throws -> [String: FeatureAccess] {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        await activeCore.runFacadeOperation {}
        return try await activeCore.features.refreshFeatures()
    }

    // MARK: - Purchases

    /// Restores purchases via Test Store, configured `NuxiePurchaseDelegate`, or native StoreKit 2.
    public func restorePurchases() async -> RestoreResult {
        guard let activeCore = lock.withLock({ core }) else {
            return .failed(NuxieError.notConfigured)
        }
        do {
            return try await activeCore.transactionService.restore()
        } catch {
            return .failed(error)
        }
    }

    /// Updates the purchase delegate at runtime.
    public func setPurchaseDelegate(_ delegate: NuxiePurchaseDelegate?) {
        guard let activeCore = requireCore(logging: "setPurchaseDelegate") else { return }
        activeCore.runtimeSettings.setPurchaseDelegate(delegate)
    }

    /// Updates StoreKit transaction finishing ownership at runtime.
    public func setPurchaseHandlingMode(_ mode: NuxieConfiguration.PurchaseHandlingMode) {
        guard let activeCore = requireCore(logging: "setPurchaseHandlingMode") else { return }
        activeCore.runtimeSettings.setPurchaseHandlingMode(mode)
    }

    // MARK: - Testing Hooks

    @_spi(Testing)
    @discardableResult
    public func flushEventsForTesting() async throws -> Int {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        return try await activeCore.syncCoordinator.flushEvents()
    }

    @_spi(Testing)
    public func syncForTesting() async throws {
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        _ = try await activeCore.syncCoordinator.sync()
    }

    // MARK: - Private

    private func requireCore(logging method: String) -> NuxieCore? {
        guard let activeCore = lock.withLock({ core }) else {
            LogWarning("\(method) called before NuxieSDK.shared.setup(with:)")
            return nil
        }
        return activeCore
    }
}

private final class LockedResetContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func complete() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !completed else { return [] }
            completed = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        pending.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyDone: Bool = lock.withLock {
                if completed { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyDone {
                continuation.resume()
            }
        }
    }
}
