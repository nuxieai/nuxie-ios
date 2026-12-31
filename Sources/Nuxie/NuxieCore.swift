import Foundation
#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
import NuxEngine
#endif

/// Test injection seam for `NuxieCore`. Any `nil` field uses the production implementation.
struct NuxieCoreOverrides {
    var api: (any NuxieSyncApiProtocol)?
    var webFunnelApi: (any WebFunnelApiProtocol)?
    var openExternalURL: (@Sendable (URL) async -> Bool)?
    var dateProvider: DateProviderProtocol?
    var sleepProvider: SleepProviderProtocol?
    var productService: ProductService?
    var nativePurchaseAdapter: (any NativeStoreKitPurchasing)?
    var transactionRecoverySources: StoreTransactionRecoverySources?
    var pendingPurchaseStore: PendingPurchaseStoreProtocol?
    var transactionEvidenceStore: TransactionEvidenceStoreProtocol?
    var purchaseAccountOwnershipStore: PurchaseAccountOwnershipStoreProtocol?
    var testStore: (any NuxieTestStorePurchasing)?
    var syncCoordinatorConfiguration: SyncCoordinatorConfiguration?
    var startupMetrics: PrimerStartupMetrics?
    var prewarmGfx: (@Sendable () async -> Bool)?
    var debugBuild: Bool?
    var isSimulator: Bool?
    var isSandboxReceipt: Bool?
    var bundleIdentifier: String?
    var detectedURLSchemesHeader: String?
    var confirmPreviewSession: (@Sendable () async -> Bool)?
    var confirmSimulatedPurchase: (@Sendable (StoreProduct) async -> SimulatedPurchaseChoice)?
}

/// Isolated runtime wiring supplied to `NuxieCore` when running inside a `PreviewSession` (`ps:*`).
struct PreviewCoreRuntime: Sendable {
    let sessionInfo: PreviewSessionInfo
    let storageRoot: URL
    let transport: PreviewTransportController
    let isEnded: Bool
    let confirmSimulatedPurchase: (@Sendable (StoreProduct) async -> SimulatedPurchaseChoice)?
    let onCommandMetadata: @Sendable (PreviewCommandMetadata) async -> Void
    let onSessionEnded: @Sendable (PreviewSessionEndedReason) async -> Void
}

enum NuxieBuild {
    #if DEBUG
    static let isDebug = true
    #else
    static let isDebug = false
    #endif

    #if targetEnvironment(simulator)
    static let isSimulator = true
    #else
    static let isSimulator = false
    #endif

    static var isSandboxAppStoreReceipt: Bool {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    static var currentBundleIdentifier: String? {
        let raw = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }
}

/// Composition root built once per `NuxieSDK.setup(with:)` lifecycle.
///
/// Directly wires `SyncStore` (`sync.db`) → `SyncCoordinator` → `FeatureService` + `StoreKit/` + `Nux/`.
final class NuxieCore: @unchecked Sendable {
    let instanceId: UUID
    let configuration: NuxieSetupConfiguration
    let runtimeSettings: NuxSettings

    let dateProvider: DateProviderProtocol
    let sleepProvider: SleepProviderProtocol
    let contextBuilder: NuxieContextBuilder
    let api: any NuxieSyncApiProtocol
    let webFunnelApi: any WebFunnelApiProtocol
    let syncStore: SyncStore
    let syncCoordinator: SyncCoordinator
    let identity: IdentityService
    let featureInfo: FeatureInfo
    let features: FeatureService
    let webFunnel: WebFunnelService
    let productService: ProductService
    let previewPurchaseStore: PreviewSimulatedPurchaseStore?
    let previewRuntime: PreviewCoreRuntime?
    let transactionRecoverySources: StoreTransactionRecoverySources
    let transactionObserver: TransactionObserver
    let transactionService: TransactionService
    let systemEvents: SystemEventSink
    let appLifecycleTracker: AppLifecycleTracker
    let lifecycleObserver: NuxieLifecycleObserver
    let startupMetrics: PrimerStartupMetrics
    let primerDirectory: URL
    let primerFiles: PrimerFiles
    let nuxExperiences: (any PrimerExperienceRunner)?
    private let prewarmGfx: @Sendable () async -> Bool

    let initialInstallId: UUID
    let initialSnapshot: SyncStateSnapshot

    private let publishedCustomDataCache: PublishedCustomDataCache
    private let runnerStateLock = NSLock()
    private var startupTasks: [Task<Void, Never>] = []
    private var facadeStreamContinuation: AsyncStream<@Sendable () async -> Void>.Continuation?
    private var facadeDrainTask: Task<Void, Never>?
    private var nuxAdmissionCounter: UInt64 = 0
    private var isShutDown: Bool = false

    init(
        instanceId: UUID = UUID(),
        configuration: NuxieSetupConfiguration,
        featureInfo: FeatureInfo,
        overrides: NuxieCoreOverrides = .init(),
        previewTransport: PreviewTransportController? = nil,
        previewRuntime: PreviewCoreRuntime? = nil,
        onPlatformRuntimeIdentifier: (@Sendable (String?) async -> Void)? = nil,
        onWebClaimRedeemed: @escaping @Sendable (WebClaimRedemptionResult, UInt64) async -> Void = { _, _ in },
        onWebClaimFailed: @escaping @Sendable (WebFunnelError, UInt64) async -> Void = { _, _ in }
    ) throws {
        let startupMetrics = overrides.startupMetrics ?? PrimerStartupMetrics()
        self.startupMetrics = startupMetrics
        if let customPrewarm = overrides.prewarmGfx {
            self.prewarmGfx = customPrewarm
        } else {
            #if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
            self.prewarmGfx = { await NuxieNativeSharedRenderer.shared.prewarm() }
            #else
            self.prewarmGfx = { false }
            #endif
        }
        self.instanceId = instanceId
        self.configuration = configuration
        self.featureInfo = featureInfo
        self.previewRuntime = previewRuntime
        self.runtimeSettings = NuxSettings(
            purchaseDelegate: configuration.purchaseDelegate,
            purchaseHandlingMode: configuration.purchaseHandlingMode,
            passiveStoreSync: configuration.passiveStoreSync,
            allowRemoteBillingAuthoritySwitch: configuration.allowRemoteBillingAuthoritySwitch
        )

        let dateProvider = overrides.dateProvider ?? SystemDateProvider()
        let sleepProvider = overrides.sleepProvider ?? SystemSleepProvider()
        self.dateProvider = dateProvider
        self.sleepProvider = sleepProvider
        self.contextBuilder = NuxieContextBuilder()

        let internalConfig = configuration.internalConfiguration
        let effectiveTransport = previewRuntime?.transport ?? previewTransport
        let dbURL: URL
        let primerDirectory: URL
        let purchaseStorageRoot: URL?
        let purchaseStorageNamespace: String?
        if let previewRuntime {
            dbURL = previewRuntime.storageRoot.appendingPathComponent("sync.db", isDirectory: false)
            primerDirectory = previewRuntime.storageRoot.appendingPathComponent("nux", isDirectory: true)
            purchaseStorageRoot = previewRuntime.storageRoot
            purchaseStorageNamespace = "preview-\(previewRuntime.sessionInfo.namespace)"
        } else {
            dbURL = PrimerInstall.syncDatabaseURL(
                storagePath: internalConfig.customStoragePath,
                apiKey: configuration.apiKey,
                endpoint: configuration.apiEndpoint
            )
            primerDirectory = PrimerInstall.directory(
                storagePath: internalConfig.customStoragePath,
                apiKey: configuration.apiKey,
                endpoint: configuration.apiEndpoint
            )
            purchaseStorageRoot = internalConfig.customStoragePath
            purchaseStorageNamespace = nil
        }
        let defaultPublicationEnvironment = configuration.apiKey.hasPrefix("pk_test_") ? "test" : "live"
        let syncStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: IdentityService.generateAnonymousId(),
            nowProvider: { dateProvider.now() },
            publicationTrustRoots: PrimerTrustRoots.keys(for: configuration.environment),
            defaultPublicationEnvironment: defaultPublicationEnvironment
        )
        self.syncStore = syncStore

        // Read initial durable install + cached snapshot synchronously for frame-0 hydration.
        // Cached publications are fast-verified against the pinned Ed25519 trust roots
        // during `SyncStore.init`, failing closed on rotation or tampering.
        let initialInstall = syncStore.initialInstallSnapshot
        let initialSnapshot = syncStore.initialSynchronousState
        self.initialInstallId = initialInstall.installId
        self.initialSnapshot = initialSnapshot
        if previewRuntime == nil, initialSnapshot.distinctId == initialInstall.currentDistinctId {
            self.runtimeSettings.setMigrationState(
                initialSnapshot.migration,
                forDistinctId: initialSnapshot.distinctId
            )
        }
        startupMetrics.recordCacheHydrated(isWarmCache: syncStore.hasWarmHydratedCache)

        let primerFiles = PrimerFiles(
            directory: primerDirectory,
            session: internalConfig.urlSession ?? .shared
        )
        self.primerDirectory = primerDirectory
        self.primerFiles = primerFiles

        let identity = IdentityService(
            initialDistinctId: initialInstall.initialDistinctId,
            currentDistinctId: initialInstall.currentDistinctId,
            personGeneration: initialInstall.personGeneration
        )
        self.identity = identity

        let publishedCustomDataCache = PublishedCustomDataCache(
            initialData: previewRuntime?.isEnded == true ? nil : initialSnapshot.published?.sdkCustomData
        )
        self.publishedCustomDataCache = publishedCustomDataCache

        let api: any NuxieSyncApiProtocol = overrides.api ?? NuxieSyncApi(
            apiKey: configuration.apiKey,
            baseURL: configuration.apiEndpoint,
            urlSession: internalConfig.urlSession,
            previewTransport: effectiveTransport,
            identityProofProvider: { [weak identity] in
                identity?.getIdentityProof()
            },
            detectedURLSchemesHeader: overrides.detectedURLSchemesHeader
                ?? PreviewURLSchemeCollector.collectHeaderValue(from: Bundle.main.infoDictionary)
        )
        self.api = api

        let webFunnelApi: any WebFunnelApiProtocol = overrides.webFunnelApi ?? WebFunnelApi(
            apiKey: configuration.apiKey,
            baseURL: configuration.webApiEndpoint,
            urlSession: internalConfig.urlSession,
            previewTransport: effectiveTransport
        )
        self.webFunnelApi = webFunnelApi

        let runner: (any PrimerExperienceRunner)?
        if !configuration.experiencesEnabled {
            runner = nil
        } else if let configuredRunner = configuration.nuxExperiences {
            runner = configuredRunner
        } else {
            #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
            if Thread.isMainThread {
                runner = MainActor.assumeIsolated { PrimerHost() }
            } else {
                runner = DispatchQueue.main.sync {
                    MainActor.assumeIsolated { PrimerHost() }
                }
            }
            #else
            runner = nil
            #endif
        }
        self.nuxExperiences = runner

        // Register a synchronous boot `haveProvider`, `bootstrapProvider`, and
        // `inlineBlobHandler` only when an experience runner is actually available
        // (skipping macOS, Mac Catalyst, and machine-less builds where `runner == nil`,
        // which would otherwise advertise iOS bootstrap and persist unpruned files).
        let bootHaveProvider: SyncCoordinator.ScopedHaveProvider?
        let bootstrapProvider: SyncCoordinator.BootstrapProvider?
        let inlineBlobHandler: SyncCoordinator.InlineBlobHandler?
        let inlineProtectionEpochProvider: SyncCoordinator.InlineProtectionEpochProvider?
        if runner != nil {
            let trustRoots = PrimerTrustRoots.keys(for: configuration.environment)
            bootHaveProvider = { @Sendable [weak syncStore, weak identity] in
                guard let syncStore, let identity else {
                    return HeldCopies(installId: nil, distinctIds: [], copies: [])
                }
                let install = await syncStore.installState()
                let currentDistinct = identity.snapshot().distinctId
                guard IdentityService.utf8Equal(install.currentDistinctId, currentDistinct) else {
                    return HeldCopies(installId: install.installId, distinctIds: [], copies: [])
                }
                return HeldCopies(
                    installId: install.installId,
                    distinctIds: [currentDistinct],
                    copies: []
                )
            }
            bootstrapProvider = { @Sendable [primerFiles] in
                let cachedHashes = primerFiles.cachedSha256Hashes(limit: SyncBootstrapRequest.maxHaveBlobs)
                return SyncBootstrapRequest(
                    platform: "ios",
                    haveBlobs: cachedHashes,
                    inlineBudgetBytes: SyncBootstrapRequest.defaultInlineBudgetBytes,
                    acceptBlobEncodings: ["gzip"]
                )
            }
            inlineBlobHandler = { @Sendable [primerFiles] blobs, updatedSnapshot in
                guard let published = updatedSnapshot.published else { return }
                let verifiedPublications: [PrimerPublication]
                if let preverified = published.verifiedCatalog,
                   preverified.matches(
                       defaultEnvironment: defaultPublicationEnvironment,
                       trustRoots: trustRoots
                   ) {
                    verifiedPublications = preverified.publications
                } else {
                    verifiedPublications = published.experiences.compactMap {
                        PrimerPublication(
                            syncEntry: $0,
                            defaultEnvironment: defaultPublicationEnvironment,
                            trustedKeys: trustRoots
                        )
                    }
                }
                _ = await PrimerBootstrapBlobIngestor.ingest(
                    blobs: blobs,
                    verifiedPublications: verifiedPublications,
                    files: primerFiles
                )
            }
            inlineProtectionEpochProvider = { @Sendable [primerFiles] in
                primerFiles.currentInlineProtectionEpoch()
            }
        } else {
            bootHaveProvider = nil
            bootstrapProvider = nil
            inlineBlobHandler = nil
            inlineProtectionEpochProvider = nil
        }

        // Late-bound boxes bridge SyncCoordinator/TransactionObserver/FeatureService cleanly.
        let featureServiceBox = LateBoundActorBox<FeatureService>()
        let transactionObserverBox = LateBoundActorBox<TransactionObserver>()
        let runtimeSettingsRef = self.runtimeSettings
        let suppressBackgroundWork = configuration.internalConfiguration.suppressBackgroundWork
        let onMigrationDirective: (@Sendable (NuxieMigrationState?, String?) -> Void)?
        if previewRuntime == nil {
            onMigrationDirective = { migration, distinctId in
                let authorityChanged = runtimeSettingsRef.setMigrationState(
                    migration,
                    forDistinctId: distinctId
                )
                if authorityChanged, let observer = transactionObserverBox.get() {
                    Task {
                        await observer.handlePurchaseSettingsChanged(runRecovery: !suppressBackgroundWork)
                    }
                }
            }
        } else {
            onMigrationDirective = nil
        }

        let syncCoordinator = SyncCoordinator(
            api: api,
            store: syncStore,
            configuration: overrides.syncCoordinatorConfiguration ?? SyncCoordinatorConfiguration(),
            scopedHaveProvider: bootHaveProvider,
            bootstrapProvider: bootstrapProvider,
            inlineBlobHandler: inlineBlobHandler,
            inlineProtectionEpochProvider: inlineProtectionEpochProvider,
            startupMetrics: startupMetrics,
            isPreviewSession: previewRuntime != nil,
            identityProofProvider: { [weak identity] distinctId in
                identity?.identityProof(for: distinctId)
            },
            sessionProofProvider: { [weak identity] sessionId, distinctId in
                identity?.sessionProof(for: sessionId, distinctId: distinctId)
            },
            onReleaseSessionProof: { [weak identity] sessionId in
                identity?.releaseSessionProof(sessionId)
            },
            onPublishedCustomDataChanged: { [weak publishedCustomDataCache] customData in
                publishedCustomDataCache?.update(customData)
            },
            onPreviewCommandMetadata: previewRuntime?.onCommandMetadata,
            onPreviewSessionEnded: previewRuntime?.onSessionEnded,
            onPlatformRuntimeIdentifier: onPlatformRuntimeIdentifier,
            onMigrationDirective: onMigrationDirective
        )
        self.syncCoordinator = syncCoordinator

        let systemEvents = SyncSystemEventSink(coordinator: syncCoordinator, contextBuilder: contextBuilder)
        self.systemEvents = systemEvents

        let productService = overrides.productService ?? ProductService()
        self.productService = productService

        let appIdentifier = Bundle.main.bundleIdentifier ?? "com.nuxie.unknown"
        let purchaseScope = PurchaseStorageScope(
            appIdentifier: appIdentifier,
            apiKey: configuration.apiKey,
            testStoreEnabled: configuration.testStoreEnabled,
            storageNamespace: purchaseStorageNamespace
        )
        let pendingStore = overrides.pendingPurchaseStore ?? PendingPurchaseStore(
            customStoragePath: purchaseStorageRoot,
            scope: purchaseScope
        )
        let evidenceStore = overrides.transactionEvidenceStore ?? TransactionEvidenceStore(
            customStoragePath: purchaseStorageRoot,
            scope: purchaseScope
        )
        let ownershipStore = overrides.purchaseAccountOwnershipStore ?? PurchaseAccountOwnershipStore(
            customStoragePath: purchaseStorageRoot,
            scope: purchaseScope
        )

        let transactionRecoverySources = overrides.transactionRecoverySources ?? LiveStoreTransactionRecoverySources()
        self.transactionRecoverySources = transactionRecoverySources

        let transactionObserver = TransactionObserver(
            syncCoordinator: syncCoordinator,
            identity: identity,
            settings: runtimeSettings,
            scope: purchaseScope,
            evidenceStore: evidenceStore,
            ownershipStore: ownershipStore,
            pendingPurchaseStore: pendingStore,
            eventSink: systemEvents,
            recoverySources: transactionRecoverySources,
            dateProvider: dateProvider,
            testStoreEnabled: configuration.testStoreEnabled,
            previewSessionActive: previewRuntime != nil,
            onReconcilingChanged: { reconciling in
                if let features = featureServiceBox.get() {
                    await features.setReconcilingPurchases(reconciling)
                }
            }
        )
        self.transactionObserver = transactionObserver
        transactionObserverBox.set(transactionObserver)

        let features = FeatureService(
            syncCoordinator: syncCoordinator,
            featureInfo: featureInfo,
            initialDistinctId: identity.getDistinctId(),
            initialIdentityGeneration: identity.snapshot().personGeneration,
            dateProvider: dateProvider,
            flushPendingPurchases: {
                if let observer = transactionObserverBox.get() {
                    await observer.flushPendingPurchases()
                }
            }
        )
        self.features = features
        featureServiceBox.set(features)

        let webFunnel = WebFunnelService(
            coreInstanceId: instanceId,
            api: webFunnelApi,
            syncCoordinator: syncCoordinator,
            features: features,
            identity: identity,
            dateProvider: dateProvider,
            sleepProvider: sleepProvider,
            openURL: overrides.openExternalURL,
            onClaimRedeemed: onWebClaimRedeemed,
            onClaimFailed: onWebClaimFailed,
            onWebSessionReturn: { webReturn in
                guard let runner else { return }
                await runner.handleWebSurfaceReturn(webReturn)
            }
        )
        self.webFunnel = webFunnel

        let previewPurchaseStore: PreviewSimulatedPurchaseStore?
        if let previewRuntime {
            previewPurchaseStore = PreviewSimulatedPurchaseStore(
                simulator: syncCoordinator,
                confirmPurchase: previewRuntime.confirmSimulatedPurchase ?? overrides.confirmSimulatedPurchase
            )
        } else {
            previewPurchaseStore = nil
        }
        self.previewPurchaseStore = previewPurchaseStore

        let testStore: (any NuxieTestStorePurchasing)?
        if let overrideStore = overrides.testStore {
            testStore = overrideStore
        } else if configuration.testStoreEnabled {
            testStore = NuxieTestStore(granting: syncCoordinator)
        } else {
            testStore = nil
        }

        self.transactionService = TransactionService(
            productService: productService,
            transactionObserver: transactionObserver,
            identity: identity,
            settings: runtimeSettings,
            eventSink: systemEvents,
            nativePurchaseAdapter: overrides.nativePurchaseAdapter ?? NativeStoreKitPurchaseAdapter(),
            previewPurchaseStore: previewPurchaseStore,
            testStore: testStore,
            scope: purchaseScope,
            pendingPurchaseStore: pendingStore,
            dateProvider: dateProvider
        )

        let lifecycleTracker = AppLifecycleTracker(
            dateProvider: { dateProvider.now() },
            eventSink: systemEvents
        )
        self.appLifecycleTracker = lifecycleTracker

        // Start serial FIFO facade admission lane before lifecycleObserver so foreground/background
        // Sync transitions serialize strictly in arrival order alongside identify / trigger / reset.
        var continuation: AsyncStream<@Sendable () async -> Void>.Continuation!
        let stream = AsyncStream<@Sendable () async -> Void> { cont in
            continuation = cont
        }
        self.facadeStreamContinuation = continuation
        self.facadeDrainTask = Task {
            for await op in stream {
                await op()
            }
        }

        let suppressBackground = internalConfig.suppressBackgroundWork || (previewRuntime?.isEnded == true)
        let lifecycleContinuation = continuation!
        self.lifecycleObserver = NuxieLifecycleObserver(
            appLifecycleTracker: lifecycleTracker,
            onForeground: {
                // Deliver presence synchronously on MainActor per PrimerExperienceRunner contract.
                if let runner {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { runner.presence(here: true) }
                    } else {
                        DispatchQueue.main.sync { MainActor.assumeIsolated { runner.presence(here: true) } }
                    }
                }
                if !suppressBackground {
                    lifecycleContinuation.yield {
                        await syncCoordinator.startForeground()
                        await transactionObserver.recoverAndFlush()
                        await webFunnel.scheduleForegroundReconciliation()
                    }
                }
            },
            onBackground: {
                // Deliver background presence synchronously BEFORE UIKit suspends the app.
                if let runner {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { runner.presence(here: false) }
                    } else {
                        DispatchQueue.main.sync { MainActor.assumeIsolated { runner.presence(here: false) } }
                    }
                }
                lifecycleContinuation.yield {
                    await syncCoordinator.stopForeground()
                }
            }
        )

        // Frame-0 synchronous FeatureInfo hydration when cached facts exist on disk!
        if previewRuntime?.isEnded != true {
            hydrateFeatureInfoSynchronously(from: initialSnapshot, identityGeneration: identity.snapshot().personGeneration)
        } else {
            let info = featureInfo
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    info.reset(identityGeneration: identity.snapshot().personGeneration, notifyDelegate: false)
                }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        info.reset(identityGeneration: identity.snapshot().personGeneration, notifyDelegate: false)
                    }
                }
            }
        }
    }

    /// Enqueues a facade mutation (`identify`, `trigger`, `reset`) in strict FIFO call order.
    @discardableResult
    func enqueueFacadeOperation(_ op: @escaping @Sendable () async -> Void) -> Bool {
        let cont = runnerStateLock.withLock { isShutDown ? nil : facadeStreamContinuation }
        guard let cont else { return false }
        if case .terminated = cont.yield(op) {
            return false
        }
        return true
    }

    /// Enqueues a facade mutation in strict FIFO call order and awaits its completion.
    func runFacadeOperation(_ op: @escaping @Sendable () async -> Void) async {
        let cont = runnerStateLock.withLock { isShutDown ? nil : facadeStreamContinuation }
        guard let cont else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let result = cont.yield {
                await op()
                done.resume()
            }
            if case .terminated = result {
                done.resume()
            }
        }
    }

    /// Starts live feature observation, StoreKit recovery, foreground sync presence, and Nux runner.
    func start() {
        let suppressBackground = configuration.internalConfiguration.suppressBackgroundWork || (previewRuntime?.isEnded == true)
        let initialSnapshot = self.initialSnapshot
        let runner = nuxExperiences
        var tasks: [Task<Void, Never>] = []

        // Start FeatureService live observation + deadline timer (skipped when fail-closed ended).
        if previewRuntime?.isEnded != true {
            tasks.append(Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.features.start(initialSnapshot: initialSnapshot)
            })
        }

        // Start StoreKit observer + recovery.
        tasks.append(Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.transactionObserver.start(runInitialRecovery: !suppressBackground)
        })

        // Start Nux runner + cache-first publication hydration!
        var experienceServices: PrimerExperienceServices?
        if let runner {
            let services = nuxExperienceServices()
            experienceServices = services
            let defaultEnv = syncCoordinator.defaultPublicationEnvironment

            // Serialize initial identity + runner.begin on the FIFO facade lane so an
            // immediate post-setup `identify()` or `reset()` always runs strictly after it.
            let runnerReady = AsyncStream<Void>.makeStream()
            let enqueued = enqueueFacadeOperation { [weak self] in
                defer {
                    runnerReady.continuation.yield(())
                    runnerReady.continuation.finish()
                }
                guard let self else { return }
                let currentId = self.identity.snapshot()
                await MainActor.run {
                    runner.presence(here: true)
                    runner.personIs(currentId.personGeneration, distinctId: currentId.distinctId)
                }
                await runner.begin(services)
            }
            if !enqueued {
                runnerReady.continuation.finish()
            }

            // `PrimerHost` subscribes directly to `PrimerSyncChannel.stateUpdates(replayCurrent: true)`
            // in strict monotonic `stateSequence` order for both publications and `410` tombstones.
            // Only keep the legacy observer bridge for custom/test `PrimerExperienceRunner` implementations.
            if !runner.handlesSyncStateDirectly {
                let obsTask = Task { [weak self] in
                    for await _ in runnerReady.stream { break }
                    guard let self, !Task.isCancelled else { return }
                    // Use the coordinator's monotonic replay stream as the sole source of
                    // startup and live catalogs so startup delivery can never roll back a
                    // newer catalog committed while the runner was starting.
                    let stream = await self.syncCoordinator.stateUpdates(replayCurrent: true)
                    struct DeliveredCatalogKey: Equatable {
                        let person: UInt64
                        let distinctId: String
                        let assetBase: URL
                        let publications: [PrimerPublication]
                    }
                    var lastSeenInput: (UInt64, String, URL?, SyncPublished)?
                    var lastDeliveredKey: DeliveredCatalogKey?

                    for await snap in stream {
                        guard !Task.isCancelled else { break }
                        if snap.isTombstoned {
                            lastSeenInput = nil
                            lastDeliveredKey = nil
                            // Fence legacy tombstone withdrawal to the active tombstoned install so a
                            // delayed observer tick after `reset()` cannot clear the new install.
                            let liveInstall = await self.syncCoordinator.installState()
                            guard liveInstall.isTombstoned, snap.installId == liveInstall.installId else { continue }
                            let admission = self.nextNuxAdmission()
                            await runner.withdraw(admission: admission, reason: .cleared)
                            continue
                        }
                        guard let pub = snap.published else { continue }
                        let activeSnapshot = self.identity.snapshot()
                        if let snapDistinct = snap.distinctId,
                           !IdentityService.utf8Equal(snapDistinct, activeSnapshot.distinctId) {
                            continue
                        }
                        let person = activeSnapshot.personGeneration
                        let distinctId = activeSnapshot.distinctId
                        if let seen = lastSeenInput,
                           seen.0 == person,
                           PrimerBundleSignatureVerifier.utf8Equal(seen.1, distinctId),
                           seen.2 == snap.assetBaseUrl,
                           seen.3.isByteEqual(to: pub) {
                            continue
                        }
                        lastSeenInput = (person, distinctId, snap.assetBaseUrl, pub)
                        let (resolvedBase, publications) = self.resolvePublications(
                            pub,
                            assetBase: snap.assetBaseUrl,
                            defaultEnv: defaultEnv
                        )
                        let key = DeliveredCatalogKey(
                            person: person,
                            distinctId: distinctId,
                            assetBase: resolvedBase,
                            publications: publications
                        )
                        if lastDeliveredKey != key {
                            lastDeliveredKey = key
                            let admission = self.nextNuxAdmission()
                            await runner.profile(publications, assetBase: resolvedBase, person: person, admission: admission)
                        }
                    }
                }
                tasks.append(obsTask)
            }
        }

        // Start app lifecycle observer + foreground presence.
        lifecycleObserver.start(emitLaunchEvents: !suppressBackground)

        if !suppressBackground {
            // Kick off process-wide Metal renderer + default system font prewarm
            // in parallel with foreground sync only when an experience runner exists
            // (skipping macOS / machine-less builds where `runner == nil`).
            if configuration.experiencesEnabled, runner != nil {
                let prewarmGfx = self.prewarmGfx
                tasks.append(Task(priority: .userInitiated) { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let ready = await prewarmGfx()
                    guard ready, !Task.isCancelled else { return }
                    self.startupMetrics.recordGfxReady()
                })
                // Thread 3: warm StoreKit 2 products + ownership snapshots in parallel
                // with `/v1/sync` and Metal prewarm when cached product IDs exist,
                // sharing `PrimerHost`'s `PrimerProductDiskCache` so `clearEntitlements()`
                // epoch fencing applies atomically. Bounded with a cancellation-responsive
                // race so a stalled StoreKit call can never block `shutdown()`.
                if let productCache = experienceServices?.productCache,
                   let storeService = experienceServices?.store {
                    let cachedIds = productCache.cachedProductIDs()
                    if !cachedIds.isEmpty {
                        let epoch = productCache.currentEpoch()
                        let sleepProvider = self.sleepProvider
                        tasks.append(Task(priority: .utility) {
                            await Self.runBoundedCancellable(timeout: 5.0, sleepProvider: sleepProvider) {
                                await withTaskGroup(of: Void.self) { group in
                                    for id in cachedIds {
                                        group.addTask {
                                            guard !Task.isCancelled else { return }
                                            let entitlementRev = productCache.entitlementRevision(for: id)
                                            if let live = try? await storeService.product(id: id), !Task.isCancelled {
                                                productCache.store(
                                                    product: live,
                                                    expectedEpoch: epoch,
                                                    expectedEntitlementRevision: entitlementRev
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        })
                    }
                }
            }
            tasks.append(Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.syncCoordinator.startForeground()
            })
        }

        let alreadyShutDown: Bool = runnerStateLock.withLock {
            if isShutDown { return true }
            startupTasks.append(contentsOf: tasks)
            return false
        }
        if alreadyShutDown {
            tasks.forEach { $0.cancel() }
        }
    }

    /// Cleanly tears down all background loops, observers, Nux runner, and SQLite handles.
    func shutdown() async {
        lifecycleObserver.stop()
        let (tasks, facadeCont, drainTask): (
            [Task<Void, Never>],
            AsyncStream<@Sendable () async -> Void>.Continuation?,
            Task<Void, Never>?
        ) = runnerStateLock.withLock {
            isShutDown = true
            let t = startupTasks
            startupTasks.removeAll()
            let cont = facadeStreamContinuation
            facadeStreamContinuation = nil
            let drain = facadeDrainTask
            facadeDrainTask = nil
            return (t, cont, drain)
        }

        facadeCont?.finish()
        tasks.forEach { $0.cancel() }
        for task in tasks {
            await task.value
        }
        await drainTask?.value

        await syncCoordinator.shutdown()
        await webFunnel.stop()
        await features.stop()
        await transactionObserver.stop()
        if let runner = nuxExperiences {
            await runner.end()
        }
        await primerFiles.close()
        await syncStore.close()
    }

    func getPublishedCustomData() -> SdkPublicCustomData? {
        publishedCustomDataCache.get()
    }

    func clearPublishedCustomData() {
        publishedCustomDataCache.update(nil)
    }

    func nextNuxAdmission() -> UInt64 {
        runnerStateLock.withLock {
            nuxAdmissionCounter &+= 1
            return nuxAdmissionCounter
        }
    }

    package static func runBoundedCancellable(
        timeout: TimeInterval,
        sleepProvider: any SleepProviderProtocol,
        work: @escaping @Sendable () async -> Void
    ) async {
        final class RaceState: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private var continuation: CheckedContinuation<Void, Never>?
            private var workTask: Task<Void, Never>?
            private var timerTask: Task<Void, Never>?

            func install(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
                lock.withLock {
                    guard !finished else { return false }
                    self.continuation = continuation
                    return true
                }
            }

            func attach(work: Task<Void, Never>, timer: Task<Void, Never>) {
                let cancelNow: Bool = lock.withLock {
                    if finished { return true }
                    workTask = work
                    timerTask = timer
                    return false
                }
                if cancelNow {
                    work.cancel()
                    timer.cancel()
                }
            }

            func finish() {
                let taken: (CheckedContinuation<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
                    guard !finished else { return (nil, nil, nil) }
                    finished = true
                    defer {
                        continuation = nil
                        workTask = nil
                        timerTask = nil
                    }
                    return (continuation, workTask, timerTask)
                }
                taken.1?.cancel()
                taken.2?.cancel()
                taken.0?.resume()
            }
        }

        let race = RaceState()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.install(continuation) else {
                    continuation.resume()
                    return
                }
                let workTask = Task.detached(priority: .utility) {
                    await work()
                    race.finish()
                }
                let timerTask = Task.detached(priority: .utility) {
                    try? await sleepProvider.sleep(for: timeout)
                    race.finish()
                }
                race.attach(work: workTask, timer: timerTask)
            }
        } onCancel: {
            race.finish()
        }
    }

    // MARK: - Helpers

    private func resolvePublications(
        _ published: SyncPublished,
        assetBase: URL?,
        defaultEnv: String
    ) -> (URL, [PrimerPublication]) {
        let resolvedBase = assetBase
            ?? published.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin)
            ?? configuration.apiEndpoint
        let trustRoots = PrimerTrustRoots.keys(for: configuration.environment)
        if let preverified = published.verifiedCatalog,
           preverified.matches(defaultEnvironment: defaultEnv, trustRoots: trustRoots) {
            return (resolvedBase, preverified.publications)
        }
        let publications = published.experiences.compactMap {
            PrimerPublication(
                syncEntry: $0,
                defaultEnvironment: defaultEnv,
                trustedKeys: trustRoots
            )
        }
        return (resolvedBase, publications)
    }

    private func hydrateFeatureInfoSynchronously(from snapshot: SyncStateSnapshot, identityGeneration: UInt64) {
        guard !snapshot.isTombstoned,
              let facts = snapshot.facts,
              snapshot.distinctId == nil || IdentityService.utf8Equal(snapshot.distinctId, identity.getDistinctId())
        else {
            return
        }
        let now = snapshot.adjustedNow(localNow: dateProvider.now())
        var evaluated: [String: FeatureAccess] = [:]
        evaluated.reserveCapacity(facts.access.count)
        for (key, entry) in facts.access {
            evaluated[key] = FeatureAccess.evaluate(featureId: key, entry: entry, requiredBalance: 1, at: now)
        }
        let info = featureInfo
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                info.publish(features: evaluated, state: .ready, identityGeneration: identityGeneration, notifyDelegate: false)
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    info.publish(features: evaluated, state: .ready, identityGeneration: identityGeneration, notifyDelegate: false)
                }
            }
        }
    }
}

private final class PublishedCustomDataCache: @unchecked Sendable {
    private let lock = NSLock()
    private var data: SdkPublicCustomData?

    init(initialData: SdkPublicCustomData?) {
        self.data = initialData
    }

    func get() -> SdkPublicCustomData? {
        lock.withLock { data }
    }

    func update(_ newData: SdkPublicCustomData?) {
        lock.withLock { data = newData }
    }
}

private final class LateBoundActorBox<T: AnyObject & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private weak var value: T?
    func set(_ value: T) { lock.withLock { self.value = value } }
    func get() -> T? { lock.withLock { value } }
}
