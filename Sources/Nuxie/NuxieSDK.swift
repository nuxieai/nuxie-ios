import Foundation
#if canImport(StoreKit)
import StoreKit
#endif

/// Main entry point for the Nuxie iOS SDK.
public final class NuxieSDK: @unchecked Sendable {

    // MARK: - Singleton & Version

    public static let shared = NuxieSDK()

    public var version: String { SDKVersion.current }

    // MARK: - Reactive Stores & Delegate

    /// Observable feature access store for SwiftUI (`@NuxieFeature`, `NuxieFeatureGate`, `@ObservedObject`).
    public let features = FeatureInfo()

    /// Observable `PreviewSession` state store for SwiftUI (`NuxiePreviewPillView`, `PreviewSessionEndedOverlay`, `.nuxiePreviewOverlay()`).
    public let preview = PreviewInfo()

    /// Active runtime execution mode (`.production`, `.previewSession`, or `.legacyTest`).
    public var runtimeMode: NuxieRuntimeMode {
        lock.withLock {
            if persistedPreview != nil {
                return .previewSession
            }
            return baseConfiguration?.channelMode ?? .production
        }
    }

    /// Delegate receiving feature access changes, preview session callbacks, and app action requests on MainActor.
    public weak var delegate: NuxieDelegate? {
        get { delegateLock.withLock { _delegate } }
        set { delegateLock.withLock { _delegate = newValue } }
    }

    // MARK: - Internal Lifecycle State

    private let lock = NSLock()
    private let identityAdmissionLock = NSLock()
    private let delegateLock = NSLock()
    private let previewTransitionGate = PreviewTransitionGate()
    private let previewOverlayPresenter = PreviewOverlayPresenter()
    private weak var _delegate: NuxieDelegate?
    private var core: NuxieCore?
    private var baseConfiguration: NuxieSetupConfiguration?
    private var baseOverrides: NuxieCoreOverrides = .init()
    private var previewStore: PreviewSessionStore?
    private var persistedPreview: PersistedPreviewSession?
    private var previewTransport = PreviewTransportController()
    private var pendingDeepLink: PendingDeepLink?
    private var activeDeepLinkTasks: [UUID: Task<Void, Never>] = [:]
    private var setupGeneration: UInt64 = 0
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
        preview.onStateChange = { [weak self] nextState in
            guard let self else { return }
            self.delegate?.nuxie(self, previewSessionStateDidChange: nextState)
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

            let store = PreviewSessionStore(
                customStoragePath: snapshot.internalConfiguration.customStoragePath,
                apiKey: snapshot.apiKey,
                endpoint: snapshot.apiEndpoint
            )
            var restoredPreview = store.load()
            if restoredPreview != nil,
               !Self.evaluatePreviewModeForRestoration(
                   configuration: snapshot,
                   overrides: overrides,
                   store: store
               )
            {
                LogDebug("Clearing persisted preview session because previewMode disallows previews in this build")
                store.clearAllPreviewState()
                restoredPreview = nil
            }
            let transport = PreviewTransportController()
            let previewRuntime: PreviewCoreRuntime?
            if let restoredPreview {
                if let endedReason = restoredPreview.endedReason {
                    transport.markEnded(reason: endedReason)
                } else {
                    transport.activate(
                        sessionToken: restoredPreview.sessionToken,
                        lastHandledPushSeq: restoredPreview.lastHandledPushSeq
                    )
                }
                previewRuntime = makePreviewCoreRuntime(
                    persisted: restoredPreview,
                    store: store,
                    transport: transport,
                    overrides: overrides
                )
            } else {
                previewRuntime = nil
            }

            let newCore = try makeCore(
                configuration: snapshot,
                overrides: overrides,
                previewStore: store,
                previewTransport: transport,
                previewRuntime: previewRuntime
            )

            // Enqueue startup runner bootstrap on the FIFO lane before publishing `core`
            // so a concurrent `identify()` or `reset()` can never interleave ahead of it.
            newCore.start()

            let (bufferedDeepLink, currentSetupGeneration): (PendingDeepLink?, UInt64) = lock.withLock {
                setupGeneration &+= 1
                core = newCore
                baseConfiguration = snapshot
                baseOverrides = overrides
                previewStore = store
                persistedPreview = restoredPreview
                previewTransport = transport
                isSettingUp = false
                let pending = pendingDeepLink
                pendingDeepLink = nil
                return (pending, setupGeneration)
            }

            let initialPreviewState = restoredPreview?.previewState ?? .inactive
            let initialPushSeq = restoredPreview?.lastHandledPushSeq ?? 0
            let showOverlay = snapshot.showPreviewOverlay
            let syncPreviewUI: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.preview.update(
                    state: initialPreviewState,
                    lastHandledPushSeq: initialPushSeq,
                    notify: restoredPreview != nil
                )
                self.syncPreviewOverlayOnMainActor(state: initialPreviewState, enabled: showOverlay)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { syncPreviewUI() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { syncPreviewUI() }
                }
            }

            if let bufferedDeepLink {
                spawnTrackedDeepLinkTask(
                    url: bufferedDeepLink.url,
                    claimQueryParameter: bufferedDeepLink.claimQueryParameter,
                    expectedGeneration: currentSetupGeneration
                )
            }

            LogInfo("Nuxie SDK \(SDKVersion.current) initialized (mode: \(runtimeMode.rawValue))")
        } catch {
            lock.withLock {
                isSettingUp = false
            }
            throw error
        }
    }

    /// Shuts down the SDK, cancels all foreground sync/wait loops, and closes `sync.db`.
    public func shutdown() async {
        let (activeCore, tasksToDrain, transportToClear): (NuxieCore?, [Task<Void, Never>], PreviewTransportController) = lock.withLock {
            pendingDeepLink = nil
            let pendingTasks = Array(activeDeepLinkTasks.values)
            activeDeepLinkTasks.removeAll()
            let currentTransport = previewTransport
            guard let current = core else { return (nil, pendingTasks, currentTransport) }
            setupGeneration &+= 1
            core = nil
            baseConfiguration = nil
            baseOverrides = .init()
            previewStore = nil
            persistedPreview = nil
            // Keep `currentTransport` intact until `activeCore.shutdown()` finishes so any
            // in-flight preview core requests can NEVER strip `X-Nuxie-Preview-Session` and leak
            // to Production while teardown or confirmation cancellation drains.
            previewTransport = PreviewTransportController()
            isShuttingDown = true
            return (current, pendingTasks, currentTransport)
        }
        let overlay = previewOverlayPresenter
        // Dismiss any active preview confirmation sheet BEFORE awaiting active deep-link tasks so
        // shutdown never hangs waiting for user interaction on an open confirmation alert.
        await MainActor.run {
            overlay.teardown()
        }
        for task in tasksToDrain {
            task.cancel()
        }
        for task in tasksToDrain {
            await task.value
        }
        guard let activeCore else { return }
        defer {
            lock.withLock {
                isShuttingDown = false
            }
        }
        await activeCore.shutdown()
        transportToClear.clear()
        let info = features
        let previewInfo = preview
        await MainActor.run {
            info.reset(identityGeneration: 0, notifyDelegate: false)
            previewInfo.reset(notify: false)
            overlay.teardown()
        }
    }

    // MARK: - Identity

    /// Associates this install with a known user ID and optional properties.
    public func identify(
        _ distinctId: String,
        userProperties: [String: Any]? = nil,
        userPropertiesSetOnce: [String: Any]? = nil
    ) {
        performIdentify(
            distinctId,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            proof: nil
        )
    }

    /// Associates this install with a known user ID, optional properties, and an optional
    /// in-memory signed customer identity proof (`v1.<expires>.<hmac>`).
    ///
    /// Proofs are held in memory only and are never persisted to disk or `UserDefaults`.
    /// Switching to a different `distinctId` without supplying a new `proof` clears any
    /// stale previous user's proof.
    public func identify(
        _ distinctId: String,
        userProperties: [String: Any]? = nil,
        userPropertiesSetOnce: [String: Any]? = nil,
        proof: String?
    ) {
        performIdentify(
            distinctId,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            proof: proof
        )
    }

    /// Sets or clears the in-memory signed customer identity proof (`v1.<expires>.<hmac>`)
    /// attached as `X-Nuxie-Identity-Proof` on authenticated device requests.
    ///
    /// Proofs are stored strictly in memory and are cleared automatically on `reset()`,
    /// `shutdown()`, or when switching to a different `distinctId` without a new proof.
    public func setIdentityProof(_ proof: String?) {
        guard let activeCore = requireCore(logging: "setIdentityProof") else { return }
        let normalized = IdentityService.normalizeIdentityProof(proof)
        identityAdmissionLock.withLock {
            let bound = activeCore.identity.setIdentityProofWithSession(
                normalized,
                registerInitialSession: true
            )
            activeCore.enqueueFacadeOperation {
                await activeCore.syncCoordinator.updatePendingIdentifyProof(
                    for: bound.distinctId,
                    proof: normalized,
                    sessionId: bound.sessionId
                )
            }
        }
    }

    /// Currently active in-memory signed customer identity proof, if any.
    public var identityProof: String? {
        guard let activeCore = lock.withLock({ core }) else { return nil }
        return activeCore.identity.getIdentityProof()
    }

    private func performIdentify(
        _ distinctId: String,
        userProperties: [String: Any]? = nil,
        userPropertiesSetOnce: [String: Any]? = nil,
        proof: String?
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
        let normalizedProof = IdentityService.normalizeIdentityProof(proof)
        let (changed, personChanged, idSnapshot): (Bool, Bool, IdentitySnapshot) = identityAdmissionLock.withLock {
            let result = activeCore.identity.applyIdentifyWithSession(trimmed, proof: normalizedProof)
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
                    do {
                        _ = try await activeCore.syncCoordinator.identify(
                            distinctId: trimmed,
                            sessionId: result.sessionId,
                            captureActiveProofIfNil: false
                        )
                    } catch {
                        activeCore.identity.releaseSessionProof(result.sessionId)
                    }
                    await activeCore.features.handleIdentityChanged(
                        distinctId: trimmed,
                        identityGeneration: result.snapshot.personGeneration
                    )
                } else if let normalizedProof {
                    await activeCore.syncCoordinator.updatePendingIdentifyProof(
                        for: trimmed,
                        proof: normalizedProof,
                        sessionId: result.sessionId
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
            return (result.changed, result.personChanged, result.snapshot)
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

    // MARK: - Preview Sessions (W25 / W28 / W46)

    /// Returns `true` when `url` carries a Nuxie `PreviewSession` bootstrap token
    /// (`<scheme>://nuxie-preview#token=...`, `<scheme>://nuxie-preview?token=...`,
    /// `https://<subdomain>.nuxie.app/nuxie-preview/<appPlatformId>#token=...`, or `?nuxie_preview_token=...`)
    /// and `previewMode` is not configured as `.disabled`.
    public func canHandlePreviewURL(_ url: URL) -> Bool {
        let isDisabled = lock.withLock { baseConfiguration?.previewMode == .disabled }
        guard !isDisabled else { return false }
        return PreviewURLParser.parse(url) != nil
    }

    /// Inspects an incoming Universal Link or custom URL scheme and redeems any embedded
    /// `PreviewSession` bootstrap token via `POST /v1/preview/redeem`.
    ///
    /// Returns `nil` when `url` does not carry a preview token, when `previewMode` disallows
    /// previews in this build, or when the user declines the non-Debug confirmation prompt.
    @discardableResult
    public func handlePreviewURL(
        _ url: URL,
        deviceName: String? = nil
    ) async throws -> PreviewSessionInfo? {
        guard let parsed = PreviewURLParser.parse(url) else {
            return nil
        }
        return try await redeemPreviewLink(
            parsed,
            deviceName: deviceName,
            dropSilentlyIfDisallowed: true,
            expectedGeneration: nil
        )
    }

    /// Redeems a single-use `PreviewSession` bootstrap token (or full preview URL pasted into a
    /// developer menu) via `POST /v1/preview/redeem`, persists the session in isolated storage,
    /// switches the SDK runtime into isolated `ps:*` preview mode, and presents any initial or
    /// pushed Experience immediately.
    @discardableResult
    public func startPreviewSession(
        token bootstrapToken: String,
        deviceName: String? = nil
    ) async throws -> PreviewSessionInfo {
        guard let parsed = PreviewURLParser.parseManualInput(bootstrapToken) else {
            throw PreviewSessionError.invalidBootstrapToken
        }
        guard let info = try await redeemPreviewLink(
            parsed,
            deviceName: deviceName,
            dropSilentlyIfDisallowed: false,
            expectedGeneration: nil
        ) else {
            throw PreviewSessionError.previewDisabledInBuild
        }
        return info
    }

    private func redeemPreviewLink(
        _ parsed: ParsedPreviewLink,
        deviceName: String?,
        dropSilentlyIfDisallowed: Bool,
        expectedGeneration: UInt64?
    ) async throws -> PreviewSessionInfo? {
        // Capture originating SDK lifecycle generation BEFORE waiting on `previewTransitionGate`
        // so a queued link from an earlier lifecycle can never redeem under a newly configured core.
        let originatingGeneration: UInt64 = try lock.withLock {
            guard !isShuttingDown, core != nil else {
                throw PreviewSessionError.notConfigured
            }
            if let expectedGeneration, setupGeneration != expectedGeneration {
                throw PreviewSessionError.notConfigured
            }
            return setupGeneration
        }

        return try await previewTransitionGate.run {
            let setupContext: (
                config: NuxieSetupConfiguration,
                overrides: NuxieCoreOverrides,
                store: PreviewSessionStore,
                currentCore: NuxieCore,
                transport: PreviewTransportController,
                isInPreviewMode: Bool
            ) = try self.lock.withLock {
                guard !self.isShuttingDown,
                      self.setupGeneration == originatingGeneration,
                      let config = self.baseConfiguration,
                      let store = self.previewStore,
                      let currentCore = self.core else {
                    throw PreviewSessionError.notConfigured
                }
                return (
                    config,
                    self.baseOverrides,
                    store,
                    currentCore,
                    self.previewTransport,
                    self.persistedPreview != nil
                )
            }

            let access = await Self.evaluatePreviewAccessForIncomingLink(
                configuration: setupContext.config,
                overrides: setupContext.overrides,
                store: setupContext.store,
                currentCore: setupContext.currentCore,
                isInPreviewMode: setupContext.isInPreviewMode
            )
            switch access {
            case .disallowed:
                LogDebug("Dropping preview request because previewMode disallows previews in this build")
                if dropSilentlyIfDisallowed {
                    return nil
                }
                throw PreviewSessionError.previewDisabledInBuild
            case .allowed(let requiresConfirmation):
                if requiresConfirmation {
                    let confirmed: Bool
                    if let overrideConfirm = setupContext.overrides.confirmPreviewSession {
                        confirmed = await overrideConfirm()
                    } else {
                        confirmed = await self.previewOverlayPresenter.confirmEnterPreviewMode()
                    }
                    guard confirmed else {
                        LogDebug("User cancelled entering Nuxie preview mode")
                        if dropSilentlyIfDisallowed {
                            return nil
                        }
                        throw PreviewSessionError.userCancelled
                    }
                }
            }

            // Re-validate exact SDK lifecycle generation & core identity after async build gate / confirmation.
            let activeCoreForRedeem: NuxieCore = try self.lock.withLock {
                guard !self.isShuttingDown,
                      self.setupGeneration == originatingGeneration,
                      let currentCore = self.core,
                      currentCore.instanceId == setupContext.currentCore.instanceId else {
                    throw PreviewSessionError.notConfigured
                }
                return currentCore
            }

            let resolvedDeviceName: String?
            if let deviceName {
                resolvedDeviceName = PreviewDeviceName.sanitize(deviceName)
            } else {
                resolvedDeviceName = await MainActor.run {
                    PreviewDeviceName.currentPlatformDeviceName()
                }
            }

            let redeemRequest = PreviewRedeemRequest(
                key: setupContext.config.apiKey,
                bootstrapToken: parsed.bootstrapToken,
                installId: UUID.v7(),
                deviceName: resolvedDeviceName
            )

            let redeemed: PreviewRedeemResponse
            do {
                redeemed = try await activeCoreForRedeem.api.redeemPreviewSession(redeemRequest)
            } catch {
                throw Self.mapPreviewError(error)
            }

            // Re-validate lifecycle generation BEFORE tearing down previous core or touching storage.
            let previousCore: NuxieCore? = try self.lock.withLock {
                guard !self.isShuttingDown,
                      self.setupGeneration == originatingGeneration,
                      let currentCore = self.core,
                      currentCore.instanceId == setupContext.currentCore.instanceId else {
                    throw PreviewSessionError.notConfigured
                }
                return currentCore
            }

            // Preserve URL `exp` / `experience_id` fallback if the redeem payload omitted `initial_experience_id`.
            let effectiveInitialExperienceId = redeemed.commandMetadata.initialExperienceId ?? parsed.experienceId
            let effectiveSessionInfo = PreviewSessionInfo(
                sessionId: redeemed.sessionId,
                draftId: redeemed.draftId,
                draftName: redeemed.draftName,
                draftSlug: redeemed.draftSlug,
                targetReleaseId: redeemed.targetReleaseId,
                pinMode: redeemed.pinMode,
                buildId: redeemed.buildId,
                stateGeneration: redeemed.stateGeneration,
                clockOffsetSecs: redeemed.clockOffsetSecs,
                expiresAt: redeemed.expiresAt,
                initialExperienceId: effectiveInitialExperienceId,
                lastPushedExperienceId: redeemed.lastPushedExperienceId,
                pushSeq: redeemed.pushSeq,
                deviceName: redeemed.deviceName
            )
            let effectiveCommandMetadata = PreviewCommandMetadata(
                pushSeq: redeemed.pushSeq,
                lastPushedExperienceId: redeemed.lastPushedExperienceId,
                initialExperienceId: effectiveInitialExperienceId
            )

            let newPersisted = PersistedPreviewSession(
                sessionToken: redeemed.sessionToken,
                info: effectiveSessionInfo,
                lastHandledPushSeq: 0,
                hasPresentedInitialExperience: false,
                endedReason: nil
            )

            // Tear down previous core without touching Production/Staging files on disk.
            if let previousCore {
                await previousCore.shutdown()
            }

            let canBuildPreviewCore: Bool = self.lock.withLock {
                !self.isShuttingDown && self.setupGeneration == originatingGeneration
            }
            guard canBuildPreviewCore else {
                throw PreviewSessionError.notConfigured
            }

            // Build a dedicated transport and isolated preview core before taking the commit lock.
            // Neither `newPreviewCore.start()` nor `features.reset(...)` runs until the atomic
            // generation-checked commit succeeds, preventing any side effects after `shutdown()`.
            let previewCoreTransport = PreviewTransportController()
            previewCoreTransport.activate(
                sessionToken: redeemed.sessionToken,
                lastHandledPushSeq: 0
            )
            let previewRuntime = self.makePreviewCoreRuntime(
                persisted: newPersisted,
                store: setupContext.store,
                transport: previewCoreTransport,
                overrides: setupContext.overrides
            )
            let newPreviewCore = try self.makeCore(
                configuration: setupContext.config,
                overrides: setupContext.overrides,
                previewStore: setupContext.store,
                previewTransport: previewCoreTransport,
                previewRuntime: previewRuntime
            )

            // Atomically verify lifecycle generation on MainActor, persist preview state, reset
            // `features` BEFORE `newPreviewCore.start()`, enqueue FIFO startup bootstrap, and
            // publish `self.core` under one lock so neither `shutdown()`, concurrent `identify()`,
            // nor a fast preview sync can race startup or leak side effects after invalidation.
            let personGen = newPreviewCore.identity.snapshot().personGeneration
            let committed: Bool = await MainActor.run {
                let canResetFeatures: Bool = self.lock.withLock {
                    !self.isShuttingDown && self.setupGeneration == originatingGeneration
                }
                guard canResetFeatures else { return false }

                // Publish Combine `@Published` reset outside `self.lock` so synchronous host
                // subscribers reading `NuxieSDK.shared.*` cannot deadlock on the nonrecursive lock,
                // while still running strictly before `newPreviewCore.start()`.
                self.features.reset(
                    identityGeneration: personGen,
                    notifyDelegate: false
                )

                let didCommit: Bool = self.lock.withLock {
                    guard !self.isShuttingDown,
                          self.setupGeneration == originatingGeneration else {
                        return false
                    }
                    setupContext.store.save(newPersisted)
                    newPreviewCore.start()
                    self.core = newPreviewCore
                    self.persistedPreview = newPersisted
                    self.previewTransport = previewCoreTransport
                    return true
                }
                if didCommit {
                    self.preview.update(
                        state: .active(effectiveSessionInfo),
                        lastPresentedExperienceId: nil,
                        lastHandledPushSeq: 0,
                        notify: true
                    )
                    self.syncPreviewOverlayOnMainActor(
                        state: .active(effectiveSessionInfo),
                        enabled: setupContext.config.showPreviewOverlay
                    )
                }
                return didCommit
            }
            guard committed else {
                await newPreviewCore.shutdown()
                previewCoreTransport.clear()
                throw PreviewSessionError.notConfigured
            }

            await self.handlePreviewCommandMetadata(
                effectiveCommandMetadata,
                expectedSessionId: redeemed.sessionId
            )
            return effectiveSessionInfo
        }
    }

    /// Resets server-side and local preview state (`POST /v1/preview/reset`), bumping
    /// `state_generation` (`g1 -> g2`), wiping the previous generation's isolated local caches,
    /// and starting a clean preview install.
    @discardableResult
    public func resetPreviewSession(resetClock: Bool = true) async throws -> PreviewSessionInfo {
        try await previewTransitionGate.run {
            let context: (
                config: NuxieSetupConfiguration,
                overrides: NuxieCoreOverrides,
                store: PreviewSessionStore,
                currentCore: NuxieCore,
                currentPersisted: PersistedPreviewSession,
                transport: PreviewTransportController
            ) = try self.lock.withLock {
                guard let config = self.baseConfiguration,
                      let store = self.previewStore,
                      let currentCore = self.core else {
                    throw PreviewSessionError.notConfigured
                }
                guard let currentPersisted = self.persistedPreview else {
                    throw PreviewSessionError.sessionRequired(
                        message: "An active PreviewSession is required to reset preview state."
                    )
                }
                if let endedReason = currentPersisted.endedReason {
                    throw PreviewSessionError.sessionEnded(endedReason)
                }
                return (config, self.baseOverrides, store, currentCore, currentPersisted, self.previewTransport)
            }

            await MainActor.run { self.preview.setResetting(true) }
            defer {
                Task { @MainActor [weak self] in
                    self?.preview.setResetting(false)
                }
            }

            let response: PreviewResetResponse
            do {
                response = try await context.currentCore.api.resetPreviewSession(
                    PreviewResetRequest(resetClock: resetClock)
                )
            } catch let apiErr as NuxieSyncApiError {
                if case .previewSessionEnded(let reason, _) = apiErr {
                    await self.handlePreviewSessionEnded(
                        reason: reason,
                        expectedSessionId: context.currentPersisted.info.sessionId
                    )
                }
                throw Self.mapPreviewError(apiErr)
            } catch {
                throw Self.mapPreviewError(error)
            }

            let oldGeneration = context.currentPersisted.info.stateGeneration
            let updatedInfo = PreviewSessionInfo(
                sessionId: response.sessionId,
                draftId: context.currentPersisted.info.draftId,
                draftName: context.currentPersisted.info.draftName,
                draftSlug: context.currentPersisted.info.draftSlug,
                targetReleaseId: context.currentPersisted.info.targetReleaseId,
                pinMode: context.currentPersisted.info.pinMode,
                buildId: response.buildId ?? context.currentPersisted.info.buildId,
                stateGeneration: response.stateGeneration,
                clockOffsetSecs: response.clockOffsetSecs,
                expiresAt: response.expiresAt ?? context.currentPersisted.info.expiresAt,
                initialExperienceId: context.currentPersisted.info.initialExperienceId,
                lastPushedExperienceId: response.lastPushedExperienceId ?? context.currentPersisted.info.lastPushedExperienceId,
                pushSeq: max(context.currentPersisted.info.pushSeq, response.pushSeq),
                deviceName: context.currentPersisted.info.deviceName
            )
            var updatedPersisted = context.currentPersisted
            updatedPersisted.info = updatedInfo
            context.store.save(updatedPersisted)

            await context.currentCore.shutdown()
            if oldGeneration != response.stateGeneration {
                context.store.removeStorage(
                    sessionId: response.sessionId,
                    stateGeneration: oldGeneration
                )
            }

            let persistedForCore = updatedPersisted
            let previewRuntime = self.makePreviewCoreRuntime(
                persisted: persistedForCore,
                store: context.store,
                transport: context.transport,
                overrides: context.overrides
            )
            let freshPreviewCore = try self.makeCore(
                configuration: context.config,
                overrides: context.overrides,
                previewStore: context.store,
                previewTransport: context.transport,
                previewRuntime: previewRuntime
            )
            await MainActor.run {
                self.features.reset(
                    identityGeneration: freshPreviewCore.identity.snapshot().personGeneration,
                    notifyDelegate: false
                )
            }
            freshPreviewCore.start()

            self.lock.withLock {
                self.core = freshPreviewCore
                self.persistedPreview = persistedForCore
            }

            let pushSeqAfterReset = persistedForCore.lastHandledPushSeq
            await MainActor.run {
                self.preview.update(
                    state: .active(updatedInfo),
                    lastHandledPushSeq: pushSeqAfterReset,
                    notify: true
                )
                self.syncPreviewOverlayOnMainActor(
                    state: .active(updatedInfo),
                    enabled: context.config.showPreviewOverlay
                )
            }

            await self.handlePreviewCommandMetadata(
                response.commandMetadata,
                expectedSessionId: response.sessionId
            )
            return updatedInfo
        }
    }

    /// Explicitly exits an active or fail-closed `.ended` `PreviewSession`, deletes isolated preview
    /// storage and credentials, and restores the untouched Production or Staging channel runtime.
    public func exitPreviewSession() async {
        await previewTransitionGate.runUnthrowing {
            let context: (
                config: NuxieSetupConfiguration,
                overrides: NuxieCoreOverrides,
                store: PreviewSessionStore,
                currentCore: NuxieCore?,
                hadPreview: Bool,
                transport: PreviewTransportController
            )? = self.lock.withLock {
                guard let config = self.baseConfiguration,
                      let store = self.previewStore else {
                    return nil
                }
                return (
                    config,
                    self.baseOverrides,
                    store,
                    self.core,
                    self.persistedPreview != nil,
                    self.previewTransport
                )
            }

            guard let context else { return }
            guard context.hadPreview else {
                await MainActor.run {
                    self.preview.reset(notify: false)
                    self.previewOverlayPresenter.teardown()
                }
                return
            }

            if let currentCore = context.currentCore {
                await currentCore.shutdown()
            }

            context.transport.clear()
            context.store.clearAllPreviewState()

            do {
                let restoredCore = try self.makeCore(
                    configuration: context.config,
                    overrides: context.overrides,
                    previewStore: context.store,
                    previewTransport: context.transport,
                    previewRuntime: nil
                )
                restoredCore.start()
                self.lock.withLock {
                    self.core = restoredCore
                    self.persistedPreview = nil
                }
            } catch {
                LogError("NuxieSDK failed to restore base channel core after exiting preview: \(error)")
                self.lock.withLock {
                    self.core = nil
                    self.persistedPreview = nil
                }
            }

            await MainActor.run {
                self.preview.update(state: .inactive, lastPresentedExperienceId: nil, lastHandledPushSeq: 0, notify: true)
                self.previewOverlayPresenter.teardown()
            }
        }
    }

    /// Polls `GET /v1/preview/heartbeat` for the active `PreviewSession`, dispatching any new W25
    /// `show_experience` command monotonically and transitioning fail-closed on `410`.
    @discardableResult
    public func checkPreviewHeartbeat() async throws -> PreviewSessionInfo {
        let context: (
            activeCore: NuxieCore,
            currentPersisted: PersistedPreviewSession,
            store: PreviewSessionStore
        ) = try lock.withLock {
            guard let activeCore = core, let store = previewStore else {
                throw PreviewSessionError.notConfigured
            }
            guard let currentPersisted = persistedPreview else {
                throw PreviewSessionError.sessionRequired(
                    message: "An active PreviewSession is required for preview heartbeat."
                )
            }
            if let endedReason = currentPersisted.endedReason {
                throw PreviewSessionError.sessionEnded(endedReason)
            }
            return (activeCore, currentPersisted, store)
        }

        let response: PreviewHeartbeatResponse
        do {
            response = try await context.activeCore.syncCoordinator.checkPreviewHeartbeat()
        } catch {
            throw Self.mapPreviewError(error)
        }

        let updatedInfo: PreviewSessionInfo = lock.withLock {
            guard var current = persistedPreview,
                  current.info.sessionId == context.currentPersisted.info.sessionId,
                  current.endedReason == nil else {
                return context.currentPersisted.info
            }
            let merged = PreviewSessionInfo(
                sessionId: response.sessionId,
                draftId: response.draftId ?? current.info.draftId,
                draftName: current.info.draftName,
                draftSlug: current.info.draftSlug,
                targetReleaseId: response.targetReleaseId ?? current.info.targetReleaseId,
                pinMode: response.pinMode,
                buildId: current.info.buildId,
                stateGeneration: response.stateGeneration,
                clockOffsetSecs: response.clockOffsetSecs,
                expiresAt: response.expiresAt,
                initialExperienceId: response.initialExperienceId ?? current.info.initialExperienceId,
                lastPushedExperienceId: response.lastPushedExperienceId ?? current.info.lastPushedExperienceId,
                pushSeq: max(current.info.pushSeq, response.pushSeq),
                deviceName: response.deviceName ?? current.info.deviceName
            )
            current.info = merged
            persistedPreview = current
            context.store.save(current)
            return merged
        }
        await MainActor.run {
            if self.preview.state.isActive {
                self.preview.update(state: .active(updatedInfo), notify: false)
            }
        }
        return updatedInfo
    }

    /// Executes a simulated Draft/Preview catalog purchase via `POST /v1/preview/simulate-purchase`
    /// without touching real StoreKit. Requires an active `PreviewSession`.
    @discardableResult
    public func simulatePreviewPurchase(
        productId: String,
        transactionId: String? = nil
    ) async throws -> SimulatedPurchaseResult {
        let activeCore: NuxieCore = try lock.withLock {
            guard let activeCore = core else {
                throw PreviewSessionError.notConfigured
            }
            guard let currentPersisted = persistedPreview else {
                throw PreviewSessionError.sessionRequired(
                    message: "Simulated purchases require an active PreviewSession."
                )
            }
            if let endedReason = currentPersisted.endedReason {
                throw PreviewSessionError.sessionEnded(endedReason)
            }
            return activeCore
        }
        await activeCore.runFacadeOperation {}
        do {
            let response = try await activeCore.syncCoordinator.submitSimulatedPreviewPurchase(
                productId: productId,
                transactionId: transactionId
            )
            return response.publicResult
        } catch {
            throw Self.mapPreviewError(error)
        }
    }

    // MARK: - Unified Deep Links & Web Funnels

    /// Synchronously inspects an incoming Universal Link or custom URL scheme for a Nuxie
    /// `PreviewSession` bootstrap link or Web2App / Web Surface Session claim link.
    ///
    /// Safe to call from SwiftUI `.onOpenURL` or UIKit `SceneDelegate` / `AppDelegate` callbacks
    /// **before** `NuxieSDK.shared.setup(with:)` completes: recognized links are buffered in a
    /// thread-safe single-slot queue and drained automatically as soon as `setup(with:)` finishes.
    ///
    /// Returns `true` when Nuxie claimed the URL (buffered or dispatched), or `false` so the host
    /// app's own router can continue handling it.
    @discardableResult
    public static func handleDeepLink(
        _ url: URL,
        claimQueryParameter: String? = nil
    ) -> Bool {
        shared.enqueueOrDispatchDeepLink(url, claimQueryParameter: claimQueryParameter)
    }

    /// Returns `true` when `url` carries a Web2App or Web Surface Session return claim token
    /// (`/r/<token>`, `/funnels/<platformId>/r/<token>`, `?nuxie_claim=<token>`,
    /// `?deep_link_sub1=<token>`, or the optional `claimQueryParameter`).
    public func canHandleWebClaimURL(_ url: URL, claimQueryParameter: String? = nil) -> Bool {
        WebClaimURLParser.extractToken(from: url, claimQueryParameter: claimQueryParameter) != nil
    }

    /// Inspects an incoming Universal Link, custom URL scheme, or MMP deep link and handles any
    /// embedded Nuxie `PreviewSession` bootstrap token (checked first) or Web2App / Web Surface
    /// Session claim token.
    ///
    /// If called before `setup(with:)`, recognized links are buffered for automatic drain once
    /// `setup(with:)` completes and this method returns `nil`.
    /// Returns `nil` when `url` is not a recognized Nuxie deep link, when `previewMode` disallows
    /// previews in this build, or when the user declines the non-Debug confirmation prompt.
    @discardableResult
    public func handleDeepLink(
        _ url: URL,
        claimQueryParameter: String? = nil
    ) async throws -> NuxieDeepLinkResult? {
        try await handleDeepLinkInternal(
            url,
            claimQueryParameter: claimQueryParameter,
            expectedGeneration: nil
        )
    }

    private func handleDeepLinkInternal(
        _ url: URL,
        claimQueryParameter: String?,
        expectedGeneration: UInt64?
    ) async throws -> NuxieDeepLinkResult? {
        guard !Task.isCancelled else { return nil }

        if let parsed = PreviewURLParser.parse(url) {
            let decision: (buffered: Bool, generation: UInt64?) = lock.withLock {
                if let expectedGeneration {
                    guard !isShuttingDown, setupGeneration == expectedGeneration, core != nil else {
                        return (true, nil)
                    }
                    return (false, expectedGeneration)
                }
                if core == nil {
                    if !isShuttingDown && !Task.isCancelled {
                        pendingDeepLink = PendingDeepLink(url: url, claimQueryParameter: claimQueryParameter)
                    }
                    return (true, nil)
                }
                return (false, setupGeneration)
            }
            if decision.buffered {
                return nil
            }
            guard let info = try await redeemPreviewLink(
                parsed,
                deviceName: nil,
                dropSilentlyIfDisallowed: true,
                expectedGeneration: decision.generation
            ) else {
                return nil
            }
            return .previewSession(info)
        }

        if let token = WebClaimURLParser.extractToken(
            from: url,
            claimQueryParameter: claimQueryParameter
        ) {
            let shouldSkipOrBuffered: Bool = lock.withLock {
                if let expectedGeneration {
                    return isShuttingDown || setupGeneration != expectedGeneration || core == nil
                }
                if core == nil {
                    if !isShuttingDown && !Task.isCancelled {
                        pendingDeepLink = PendingDeepLink(url: url, claimQueryParameter: claimQueryParameter)
                    }
                    return true
                }
                return false
            }
            if shouldSkipOrBuffered {
                return nil
            }
            return .webClaim(try await redeemWebClaim(token: token))
        }

        return nil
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

    // MARK: - Custom Data (`sdk_public_read` & `sdk_customer_read`)

    /// Returns the currently cached public SDK custom data projection (`sdk_custom_data`)
    /// delivered via `GET /v1/published` or `POST /v1/sync`, or `nil` when none is cached.
    public func getPublishedCustomData() -> SdkPublicCustomData? {
        guard activeEndedPreviewReason() == nil else { return nil }
        guard let activeCore = lock.withLock({ core }) else { return nil }
        return activeCore.getPublishedCustomData()
    }

    /// Returns cached `sdk_public_read` custom records matching `filter`, or all cached
    /// public records when `filter` is `nil`.
    public func getPublicCustomRecords(
        filter: SdkCustomDataFilter? = nil
    ) -> [SdkExposedCustomRecord] {
        guard let data = getPublishedCustomData() else { return [] }
        return data.filteredPublicRecords(filter)
    }

    /// Returns cached SDK-exposed custom type definitions (`sdk_public_read` and
    /// `sdk_customer_read`) matching `filter`, or all cached definitions when `filter` is `nil`.
    public func getPublishedCustomTypeDefinitions(
        filter: SdkCustomDataFilter? = nil
    ) -> [SdkExposedCustomTypeDefinition] {
        guard let data = getPublishedCustomData() else { return [] }
        return data.filteredDefinitions(filter)
    }

    /// Fetches authenticated customer-scoped custom data (`sdk_customer_read` ONLY) live from
    /// `GET /v1/custom-data` without local caching.
    ///
    /// - Parameters:
    ///   - filter: Optional `definitionId`, `namespace`, and/or `handle` filter. Specifying
    ///     `handle` without `namespace` fails closed with `SdkCustomDataError.badRequest`.
    ///   - proof: Optional per-request signed customer identity proof overriding the active
    ///     in-memory `identityProof` for this request only.
    public func fetchCustomData(
        filter: SdkCustomDataFilter? = nil,
        proof: String? = nil
    ) async throws -> SdkCustomerCustomData {
        if let endedReason = activeEndedPreviewReason() {
            throw PreviewSessionError.sessionEnded(endedReason)
        }
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        try filter?.validateForServerRequest()

        let startCoreId = activeCore.instanceId
        let startIdentity = activeCore.identity.snapshot()

        await activeCore.runFacadeOperation {}

        try verifyIdentityUnchangedForCustomData(
            expectedCoreId: startCoreId,
            expectedIdentity: startIdentity
        )

        let result: SdkCustomerCustomData
        do {
            result = try await activeCore.syncCoordinator.fetchCustomData(
                filter: filter,
                proof: proof,
                expectedDistinctId: startIdentity.distinctId
            )
        } catch {
            if (try? verifyIdentityUnchangedForCustomData(
                expectedCoreId: startCoreId,
                expectedIdentity: startIdentity
            )) == nil {
                throw SdkCustomDataError.identityChangedInFlight
            }
            throw error
        }

        try verifyIdentityUnchangedForCustomData(
            expectedCoreId: startCoreId,
            expectedIdentity: startIdentity
        )

        return result
    }

    private func verifyIdentityUnchangedForCustomData(
        expectedCoreId: UUID,
        expectedIdentity: IdentitySnapshot
    ) throws {
        let currentSnapshot: IdentitySnapshot? = lock.withLock {
            guard let active = core, active.instanceId == expectedCoreId else {
                return nil
            }
            return active.identity.snapshot()
        }
        guard let currentSnapshot,
              currentSnapshot.personGeneration == expectedIdentity.personGeneration,
              IdentityService.utf8Equal(currentSnapshot.distinctId, expectedIdentity.distinctId),
              currentSnapshot.isIdentified == expectedIdentity.isIdentified else {
            throw SdkCustomDataError.identityChangedInFlight
        }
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
        if let endedReason = activeEndedPreviewReason() {
            throw PreviewSessionError.sessionEnded(endedReason)
        }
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
        if let endedReason = activeEndedPreviewReason() {
            throw PreviewSessionError.sessionEnded(endedReason)
        }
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
        if let endedReason = activeEndedPreviewReason() {
            throw PreviewSessionError.sessionEnded(endedReason)
        }
        guard let activeCore = lock.withLock({ core }) else {
            throw NuxieError.notConfigured
        }
        await activeCore.runFacadeOperation {}
        return try await activeCore.features.refreshFeatures()
    }

    // MARK: - Purchases

    /// Restores purchases via Test Store, configured `NuxiePurchaseDelegate`, or native StoreKit 2.
    public func restorePurchases() async -> RestoreResult {
        if let endedReason = activeEndedPreviewReason() {
            return .failed(PreviewSessionError.sessionEnded(endedReason))
        }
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
        let observer = activeCore.transactionObserver
        let runRecovery = !activeCore.configuration.internalConfiguration.suppressBackgroundWork
        Task { await observer.handlePurchaseSettingsChanged(runRecovery: runRecovery) }
    }

    /// Updates StoreKit transaction finishing ownership at runtime.
    public func setPurchaseHandlingMode(_ mode: NuxieConfiguration.PurchaseHandlingMode) {
        guard let activeCore = requireCore(logging: "setPurchaseHandlingMode") else { return }
        activeCore.runtimeSettings.setPurchaseHandlingMode(mode)
        let observer = activeCore.transactionObserver
        let runRecovery = !activeCore.configuration.internalConfiguration.suppressBackgroundWork
        Task { await observer.handlePurchaseSettingsChanged(runRecovery: runRecovery) }
    }

    /// Updates whether passive read-only StoreKit 2 observation runs while in `.observer` or delegate mode.
    public func setPassiveStoreSync(_ enabled: Bool) {
        guard let activeCore = requireCore(logging: "setPassiveStoreSync") else { return }
        activeCore.runtimeSettings.setPassiveStoreSync(enabled)
        let observer = activeCore.transactionObserver
        let runRecovery = !activeCore.configuration.internalConfiguration.suppressBackgroundWork
        Task { await observer.handlePurchaseSettingsChanged(runRecovery: runRecovery) }
    }

    /// Current server-authoritative provider migration cutover state for the active customer, if any.
    public var migrationState: NuxieMigrationState? {
        guard let activeCore = lock.withLock({ core }) else { return nil }
        return activeCore.runtimeSettings.migrationState(forDistinctId: activeCore.identity.getDistinctId())
    }

    /// Convenience accessor for Experience routing canary gating (`true` when no migration
    /// directive is active or this user is enrolled in the current canary cohort).
    public var isInMigrationCanaryCohort: Bool {
        migrationState?.isInExperienceCanaryCohort ?? true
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
        await activeCore.runFacadeOperation {}
        _ = try await activeCore.syncCoordinator.sync()
    }

    internal func awaitPendingDeepLinkForTesting() async {
        let tasks = lock.withLock { Array(activeDeepLinkTasks.values) }
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Private

    private struct PendingDeepLink: Sendable {
        let url: URL
        let claimQueryParameter: String?
    }

    private enum PreviewAccessDecision: Sendable {
        case disallowed
        case allowed(requiresConfirmation: Bool)
    }

    private func enqueueOrDispatchDeepLink(
        _ url: URL,
        claimQueryParameter: String?
    ) -> Bool {
        let isPreview = PreviewURLParser.parse(url) != nil
        let isWebClaim = !isPreview
            && WebClaimURLParser.extractToken(from: url, claimQueryParameter: claimQueryParameter) != nil
        guard isPreview || isWebClaim else {
            return false
        }

        enum Action {
            case buffered
            case ignoreDisabled
            case ignoreShuttingDown
            case dispatchNow(UInt64)
        }

        let action: Action = lock.withLock {
            if isShuttingDown {
                return .ignoreShuttingDown
            }
            if core == nil {
                pendingDeepLink = PendingDeepLink(url: url, claimQueryParameter: claimQueryParameter)
                return .buffered
            }
            if isPreview, baseConfiguration?.previewMode == .disabled {
                return .ignoreDisabled
            }
            return .dispatchNow(setupGeneration)
        }

        switch action {
        case .buffered:
            return true
        case .ignoreDisabled:
            LogDebug("Ignoring preview deep link because previewMode is .disabled")
            return false
        case .ignoreShuttingDown:
            return false
        case .dispatchNow(let currentGeneration):
            spawnTrackedDeepLinkTask(
                url: url,
                claimQueryParameter: claimQueryParameter,
                expectedGeneration: currentGeneration
            )
            return true
        }
    }

    private func spawnTrackedDeepLinkTask(
        url: URL,
        claimQueryParameter: String?,
        expectedGeneration: UInt64
    ) {
        let taskId = UUID()
        // Construct AND register the task while holding `lock`; the task's very first action also
        // acquires `lock` so it can never execute before registration, re-buffer after shutdown,
        // or outlive its entry in `activeDeepLinkTasks`.
        lock.withLock {
            guard setupGeneration == expectedGeneration, !isShuttingDown, core != nil else {
                return
            }
            let task = Task { [weak self] in
                guard let self else { return }
                let shouldRun: Bool = self.lock.withLock {
                    guard !Task.isCancelled,
                          !self.isShuttingDown,
                          self.setupGeneration == expectedGeneration,
                          self.core != nil else {
                        self.activeDeepLinkTasks.removeValue(forKey: taskId)
                        return false
                    }
                    return true
                }
                guard shouldRun else { return }
                defer {
                    self.lock.withLock {
                        _ = self.activeDeepLinkTasks.removeValue(forKey: taskId)
                    }
                }
                _ = try? await self.handleDeepLinkInternal(
                    url,
                    claimQueryParameter: claimQueryParameter,
                    expectedGeneration: expectedGeneration
                )
            }
            activeDeepLinkTasks[taskId] = task
        }
    }

    private static func resolvedBundleIdentifier(overrides: NuxieCoreOverrides) -> String? {
        if let overrideId = overrides.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return overrideId.isEmpty ? nil : overrideId
        }
        return NuxieBuild.currentBundleIdentifier
    }

    /// Synchronous build-gate evaluation used during `setup(with:)` BEFORE restoring any persisted
    /// `PreviewSession` from disk (`Spec 7 §4 Layer 1`).
    ///
    /// Requires a **current** local build/sandbox signal (`DEBUG`, Simulator, or current sandbox
    /// receipt) OR a cached `platform_runtime_identifier` strictly differing from the running app's
    /// bundle identifier. Never trusts a previously cached build stamp when the current receipt
    /// environment is unavailable or production.
    private static func evaluatePreviewModeForRestoration(
        configuration: NuxieSetupConfiguration,
        overrides: NuxieCoreOverrides,
        store: PreviewSessionStore
    ) -> Bool {
        switch configuration.previewMode {
        case .disabled:
            return false
        case .enabled:
            return true
        case .automatic:
            let isDebug = overrides.debugBuild ?? NuxieBuild.isDebug
            let isSimulator = overrides.isSimulator ?? NuxieBuild.isSimulator
            if isDebug || isSimulator {
                return true
            }

            if let sandboxOverride = overrides.isSandboxReceipt {
                if sandboxOverride {
                    return true
                }
            } else if NuxieBuild.isSandboxAppStoreReceipt {
                return true
            }

            let meta = store.loadPlatformMetadata()
            if let runningId = resolvedBundleIdentifier(overrides: overrides),
               let cachedProdId = meta.platformRuntimeIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cachedProdId.isEmpty,
               cachedProdId != runningId {
                return true
            }
            return false
        }
    }

    /// Async build-gate evaluation for incoming preview links and manual tokens (`Spec 7 §4`).
    private static func evaluatePreviewAccessForIncomingLink(
        configuration: NuxieSetupConfiguration,
        overrides: NuxieCoreOverrides,
        store: PreviewSessionStore,
        currentCore: NuxieCore,
        isInPreviewMode: Bool
    ) async -> PreviewAccessDecision {
        switch configuration.previewMode {
        case .disabled:
            return .disallowed
        case .enabled:
            let isDebug = overrides.debugBuild ?? NuxieBuild.isDebug
            let isSimulator = overrides.isSimulator ?? NuxieBuild.isSimulator
            return .allowed(requiresConfirmation: !(isDebug || isSimulator))
        case .automatic:
            let isDebug = overrides.debugBuild ?? NuxieBuild.isDebug
            let isSimulator = overrides.isSimulator ?? NuxieBuild.isSimulator
            if isDebug || isSimulator {
                return .allowed(requiresConfirmation: false)
            }

            // Primary signal: TestFlight / Sandbox receipt or live StoreKit 2 AppTransaction.shared.
            if let sandboxOverride = overrides.isSandboxReceipt {
                if sandboxOverride {
                    return .allowed(requiresConfirmation: true)
                }
            } else {
                if NuxieBuild.isSandboxAppStoreReceipt {
                    return .allowed(requiresConfirmation: true)
                }
                if await isStoreKitSandboxAppTransaction() {
                    return .allowed(requiresConfirmation: true)
                }
            }

            // Secondary signal: QA bundle identifier strictly differs from synced production
            // `platform_runtime_identifier`. Fail closed when runningId or cachedProdId is missing.
            guard let runningId = resolvedBundleIdentifier(overrides: overrides) else {
                return .disallowed
            }

            var cachedProdId = store.loadPlatformMetadata().platformRuntimeIdentifier?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if (cachedProdId == nil || cachedProdId?.isEmpty == true), !isInPreviewMode {
                _ = try? await currentCore.syncCoordinator.sync()
                cachedProdId = store.loadPlatformMetadata().platformRuntimeIdentifier?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if let cachedProdId, !cachedProdId.isEmpty, cachedProdId != runningId {
                return .allowed(requiresConfirmation: true)
            }
            return .disallowed
        }
    }

    private static func isStoreKitSandboxAppTransaction() async -> Bool {
        #if canImport(StoreKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            if let result = try? await AppTransaction.shared,
               case .verified(let appTransaction) = result,
               appTransaction.environment == .xcode || appTransaction.environment == .sandbox {
                return true
            }
        }
        #endif
        return false
    }

    private func makeCore(
        configuration: NuxieSetupConfiguration,
        overrides: NuxieCoreOverrides,
        previewStore: PreviewSessionStore,
        previewTransport: PreviewTransportController,
        previewRuntime: PreviewCoreRuntime?
    ) throws -> NuxieCore {
        let coreInstanceId = UUID()
        let onPlatformRuntimeIdentifier: (@Sendable (String?) async -> Void)? = previewRuntime == nil
            ? { @Sendable [previewStore] runtimeId in
                previewStore.saveCachedPlatformRuntimeIdentifier(runtimeId)
            }
            : nil
        return try NuxieCore(
            instanceId: coreInstanceId,
            configuration: configuration,
            featureInfo: features,
            overrides: overrides,
            previewTransport: previewTransport,
            previewRuntime: previewRuntime,
            onPlatformRuntimeIdentifier: onPlatformRuntimeIdentifier,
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
    }

    private func makePreviewCoreRuntime(
        persisted: PersistedPreviewSession,
        store: PreviewSessionStore,
        transport: PreviewTransportController,
        overrides: NuxieCoreOverrides
    ) -> PreviewCoreRuntime {
        let sessionId = persisted.info.sessionId
        let storageRoot = store.storageRoot(
            sessionId: sessionId,
            stateGeneration: persisted.info.stateGeneration
        )
        return PreviewCoreRuntime(
            sessionInfo: persisted.info,
            storageRoot: storageRoot,
            transport: transport,
            isEnded: persisted.endedReason != nil,
            confirmSimulatedPurchase: overrides.confirmSimulatedPurchase,
            onCommandMetadata: { [weak self] metadata in
                await self?.handlePreviewCommandMetadata(metadata, expectedSessionId: sessionId)
            },
            onSessionEnded: { [weak self] reason in
                await self?.handlePreviewSessionEnded(reason: reason, expectedSessionId: sessionId)
            }
        )
    }

    private func handlePreviewCommandMetadata(
        _ metadata: PreviewCommandMetadata,
        expectedSessionId: String
    ) async {
        let action: (experienceId: String, pushSeq: Int, updatedInfo: PreviewSessionInfo, runner: (any PrimerExperienceRunner)?)? = lock.withLock {
            guard var current = persistedPreview,
                  current.info.sessionId == expectedSessionId,
                  current.endedReason == nil,
                  let store = previewStore else {
                return nil
            }

            if let command = metadata.showExperienceCommand {
                guard command.pushSeq > current.lastHandledPushSeq else {
                    return nil
                }
                current.lastHandledPushSeq = command.pushSeq
                current.hasPresentedInitialExperience = true
                let updatedInfo = PreviewSessionInfo(
                    sessionId: current.info.sessionId,
                    draftId: current.info.draftId,
                    draftName: current.info.draftName,
                    draftSlug: current.info.draftSlug,
                    targetReleaseId: current.info.targetReleaseId,
                    pinMode: current.info.pinMode,
                    buildId: current.info.buildId,
                    stateGeneration: current.info.stateGeneration,
                    clockOffsetSecs: current.info.clockOffsetSecs,
                    expiresAt: current.info.expiresAt,
                    initialExperienceId: metadata.initialExperienceId ?? current.info.initialExperienceId,
                    lastPushedExperienceId: command.experienceId,
                    pushSeq: command.pushSeq,
                    deviceName: current.info.deviceName
                )
                current.info = updatedInfo
                persistedPreview = current
                previewTransport.updateLastHandledPushSeq(command.pushSeq)
                store.save(current)
                return (command.experienceId, command.pushSeq, updatedInfo, core?.nuxExperiences)
            }

            if !current.hasPresentedInitialExperience,
               metadata.pushSeq == 0,
               let initialExp = metadata.initialExperienceId,
               !initialExp.isEmpty {
                current.hasPresentedInitialExperience = true
                persistedPreview = current
                store.save(current)
                return (initialExp, 0, current.info, core?.nuxExperiences)
            }

            return nil
        }

        guard let action else { return }

        await MainActor.run {
            self.preview.update(
                state: .active(action.updatedInfo),
                lastPresentedExperienceId: action.experienceId,
                lastHandledPushSeq: max(self.preview.lastHandledPushSeq, action.pushSeq),
                notify: false
            )
            self.preview.recordPresentedExperience(action.experienceId, pushSeq: action.pushSeq)
            self.delegate?.nuxie(
                self,
                didReceivePreviewShowExperience: action.experienceId,
                pushSeq: action.pushSeq
            )
        }
        if let runner = action.runner {
            await runner.presentPreviewExperience(action.experienceId)
        }
    }

    private func handlePreviewSessionEnded(
        reason: PreviewSessionEndedReason,
        expectedSessionId: String
    ) async {
        // Synchronously flip transport to fail-closed `.blockedEnded` and persist `.ended`
        // BEFORE awaiting anything so zero outbound requests can ever leak to Production.
        let transition: (info: PreviewSessionInfo, showOverlay: Bool, activeCore: NuxieCore?)? = lock.withLock {
            guard var current = persistedPreview,
                  current.info.sessionId == expectedSessionId else {
                return nil
            }
            previewTransport.markEnded(reason: reason)
            if current.endedReason == reason {
                return nil
            }
            current.endedReason = reason
            persistedPreview = current
            previewStore?.save(current)
            return (current.info, baseConfiguration?.showPreviewOverlay ?? true, core)
        }

        guard let transition else { return }

        if let activeCore = transition.activeCore {
            activeCore.clearPublishedCustomData()
            await activeCore.syncCoordinator.stopForeground()
            if let runner = activeCore.nuxExperiences {
                await runner.dismiss()
            }
        }

        let endedState = PreviewSessionState.ended(session: transition.info, reason: reason)
        await MainActor.run {
            self.features.reset(identityGeneration: 0, notifyDelegate: false)
            self.preview.update(state: endedState, notify: true)
            self.syncPreviewOverlayOnMainActor(state: endedState, enabled: transition.showOverlay)
            self.delegate?.nuxie(self, previewSessionDidEnd: reason)
        }
    }

    @MainActor
    private func syncPreviewOverlayOnMainActor(state: PreviewSessionState, enabled: Bool) {
        previewOverlayPresenter.sync(
            state: state,
            previewInfo: preview,
            enabled: enabled,
            onReset: { [weak self] in
                Task {
                    _ = try? await self?.resetPreviewSession()
                }
            },
            onReconnect: { [weak self] tokenOrURL in
                guard let self else { throw PreviewSessionError.notConfigured }
                _ = try await self.startPreviewSession(token: tokenOrURL)
            },
            onExit: { [weak self] in
                await self?.exitPreviewSession()
            }
        )
    }

    private static func mapPreviewError(_ error: Error) -> PreviewSessionError {
        if let previewErr = error as? PreviewSessionError {
            return previewErr
        }
        if let apiErr = error as? NuxieSyncApiError {
            switch apiErr {
            case .previewOverrideDisabled(let message):
                return .overrideDisabled(message: message)
            case .draftBuildRequired(let message):
                return .draftBuildRequired(message: message)
            case .previewSessionRequired(let message):
                return .sessionRequired(message: message)
            case .previewSessionEnded(let reason, _):
                return .sessionEnded(reason)
            default:
                return .networkError(apiErr.localizedDescription)
            }
        }
        return .networkError(error.localizedDescription)
    }

    private func activeEndedPreviewReason() -> PreviewSessionEndedReason? {
        lock.withLock { persistedPreview?.endedReason }
    }

    private func requireCore(logging method: String) -> NuxieCore? {
        guard let activeCore = lock.withLock({ core }) else {
            LogWarning("\(method) called before NuxieSDK.shared.setup(with:)")
            return nil
        }
        return activeCore
    }
}

private actor PreviewTransitionGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    func runUnthrowing(_ operation: @Sendable () async -> Void) async {
        await acquire()
        defer { release() }
        await operation()
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            busy = false
        }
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
