import Foundation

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

    /// Active runtime execution mode (`.production`, `.staging`, `.previewSession`, or `.legacyTest`).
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
            let restoredPreview = store.load()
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
                previewTransport: transport,
                previewRuntime: previewRuntime
            )

            // Enqueue startup runner bootstrap on the FIFO lane before publishing `core`
            // so a concurrent `identify()` or `reset()` can never interleave ahead of it.
            newCore.start()

            lock.withLock {
                core = newCore
                baseConfiguration = snapshot
                baseOverrides = overrides
                previewStore = store
                persistedPreview = restoredPreview
                previewTransport = transport
                isSettingUp = false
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
        let activeCore: NuxieCore? = lock.withLock {
            guard let current = core else { return nil }
            core = nil
            baseConfiguration = nil
            baseOverrides = .init()
            previewStore = nil
            persistedPreview = nil
            previewTransport.clear()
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
        let previewInfo = preview
        let overlay = previewOverlayPresenter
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

    // MARK: - Preview Sessions (W25 / W28)

    /// Returns `true` when `url` carries a Nuxie `PreviewSession` bootstrap token
    /// (`<scheme>://nuxie-preview?token=...` or `https://.../preview?token=...`).
    public func canHandlePreviewURL(_ url: URL) -> Bool {
        PreviewURLParser.extractBootstrapToken(from: url) != nil
    }

    /// Inspects an incoming Universal Link or custom URL scheme and redeems any embedded
    /// `PreviewSession` bootstrap token via `POST /v1/preview/redeem`.
    ///
    /// Returns `nil` when `url` does not carry a preview token so callers can fall through to
    /// web claim or app navigation handlers.
    @discardableResult
    public func handlePreviewURL(
        _ url: URL,
        deviceName: String? = nil
    ) async throws -> PreviewSessionInfo? {
        guard let token = PreviewURLParser.extractBootstrapToken(from: url) else {
            return nil
        }
        return try await startPreviewSession(token: token, deviceName: deviceName)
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
        guard let validToken = PreviewURLParser.validateBootstrapToken(bootstrapToken) else {
            throw PreviewSessionError.invalidBootstrapToken
        }
        return try await previewTransitionGate.run {
            let setupContext: (
                config: NuxieSetupConfiguration,
                overrides: NuxieCoreOverrides,
                store: PreviewSessionStore,
                currentCore: NuxieCore,
                transport: PreviewTransportController
            ) = try self.lock.withLock {
                guard let config = self.baseConfiguration,
                      let store = self.previewStore,
                      let currentCore = self.core else {
                    throw PreviewSessionError.notConfigured
                }
                return (config, self.baseOverrides, store, currentCore, self.previewTransport)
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
                bootstrapToken: validToken,
                installId: UUID.v7(),
                deviceName: resolvedDeviceName
            )

            let redeemed: PreviewRedeemResponse
            do {
                redeemed = try await setupContext.currentCore.api.redeemPreviewSession(redeemRequest)
            } catch {
                throw Self.mapPreviewError(error)
            }

            let newPersisted = PersistedPreviewSession(
                sessionToken: redeemed.sessionToken,
                info: redeemed.sessionInfo,
                lastHandledPushSeq: 0,
                hasPresentedInitialExperience: false,
                endedReason: nil
            )
            setupContext.store.save(newPersisted)
            setupContext.transport.activate(
                sessionToken: redeemed.sessionToken,
                lastHandledPushSeq: 0
            )

            // Tear down current core (Production/Staging or prior preview) without touching
            // Production/Staging files on disk, then spin up an isolated PreviewSession core.
            let previousCore = self.lock.withLock { self.core }
            if let previousCore {
                await previousCore.shutdown()
            }

            let previewRuntime = self.makePreviewCoreRuntime(
                persisted: newPersisted,
                store: setupContext.store,
                transport: setupContext.transport,
                overrides: setupContext.overrides
            )
            let newPreviewCore = try self.makeCore(
                configuration: setupContext.config,
                overrides: setupContext.overrides,
                previewTransport: setupContext.transport,
                previewRuntime: previewRuntime
            )
            await MainActor.run {
                self.features.reset(
                    identityGeneration: newPreviewCore.identity.snapshot().personGeneration,
                    notifyDelegate: false
                )
            }
            newPreviewCore.start()

            self.lock.withLock {
                self.core = newPreviewCore
                self.persistedPreview = newPersisted
            }

            await MainActor.run {
                self.preview.update(
                    state: .active(redeemed.sessionInfo),
                    lastPresentedExperienceId: nil,
                    lastHandledPushSeq: 0,
                    notify: true
                )
                self.syncPreviewOverlayOnMainActor(
                    state: .active(redeemed.sessionInfo),
                    enabled: setupContext.config.showPreviewOverlay
                )
            }

            await self.handlePreviewCommandMetadata(
                redeemed.commandMetadata,
                expectedSessionId: redeemed.sessionId
            )
            return redeemed.sessionInfo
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

    private func makeCore(
        configuration: NuxieSetupConfiguration,
        overrides: NuxieCoreOverrides,
        previewTransport: PreviewTransportController,
        previewRuntime: PreviewCoreRuntime?
    ) throws -> NuxieCore {
        let coreInstanceId = UUID()
        return try NuxieCore(
            instanceId: coreInstanceId,
            configuration: configuration,
            featureInfo: features,
            overrides: overrides,
            previewTransport: previewTransport,
            previewRuntime: previewRuntime,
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
