import Foundation

/// Test injection seam for `NuxieCore`. Any `nil` field uses the production implementation.
struct NuxieCoreOverrides {
    var api: (any NuxieSyncApiProtocol)?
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
    var debugBuild: Bool?
}

enum NuxieBuild {
    #if DEBUG
    static let isDebug = true
    #else
    static let isDebug = false
    #endif
}

/// Composition root built once per `NuxieSDK.setup(with:)` lifecycle.
///
/// Directly wires `SyncStore` (`sync.db`) → `SyncCoordinator` → `FeatureService` + `StoreKit/` + `Nux/`.
final class NuxieCore: @unchecked Sendable {
    let configuration: NuxieSetupConfiguration
    let runtimeSettings: NuxieRuntimeSettings

    let dateProvider: DateProviderProtocol
    let sleepProvider: SleepProviderProtocol
    let contextBuilder: NuxieContextBuilder
    let api: any NuxieSyncApiProtocol
    let syncStore: SyncStore
    let syncCoordinator: SyncCoordinator
    let identity: IdentityService
    let featureInfo: FeatureInfo
    let features: FeatureService
    let productService: ProductService
    let transactionObserver: TransactionObserver
    let transactionService: TransactionService
    let systemEvents: SystemEventSink
    let appLifecycleTracker: AppLifecycleTracker
    let lifecycleObserver: NuxieLifecycleObserver

    let initialInstallId: UUID
    private let initialSnapshot: SyncStateSnapshot

    private let runnerStateLock = NSLock()
    private var runnerObservationTask: Task<Void, Never>?
    private var bootstrapPublishedTask: Task<Void, Never>?
    private var nuxAdmissionCounter: UInt64 = 0

    init(
        configuration: NuxieSetupConfiguration,
        featureInfo: FeatureInfo,
        overrides: NuxieCoreOverrides = .init()
    ) throws {
        self.configuration = configuration
        self.featureInfo = featureInfo
        self.runtimeSettings = NuxieRuntimeSettings(
            purchaseDelegate: configuration.purchaseDelegate,
            purchaseHandlingMode: configuration.purchaseHandlingMode
        )

        let dateProvider = overrides.dateProvider ?? SystemDateProvider()
        let sleepProvider = overrides.sleepProvider ?? SystemSleepProvider()
        self.dateProvider = dateProvider
        self.sleepProvider = sleepProvider
        self.contextBuilder = NuxieContextBuilder()

        let internalConfig = configuration.internalConfiguration
        let dbURL = NuxInstall.syncDatabaseURL(storagePath: internalConfig.customStoragePath)
        let syncStore = try SyncStore(
            databaseURL: dbURL,
            initialDistinctId: IdentityService.generateAnonymousId(),
            nowProvider: { dateProvider.now() }
        )
        self.syncStore = syncStore

        // Read initial durable install + cached snapshot synchronously for frame-0 hydration!
        let (initialInstall, initialSnapshot) = Self.readInitialStateSynchronously(from: syncStore)
        self.initialInstallId = initialInstall.installId
        self.initialSnapshot = initialSnapshot

        let identity = IdentityService(
            initialDistinctId: initialInstall.initialDistinctId,
            currentDistinctId: initialInstall.currentDistinctId
        )
        self.identity = identity

        let api: any NuxieSyncApiProtocol = overrides.api ?? NuxieSyncApi(
            apiKey: configuration.apiKey,
            baseURL: configuration.apiEndpoint,
            urlSession: internalConfig.urlSession
        )
        self.api = api

        let syncCoordinator = SyncCoordinator(
            api: api,
            store: syncStore,
            configuration: overrides.syncCoordinatorConfiguration ?? SyncCoordinatorConfiguration()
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
            testStoreEnabled: configuration.testStoreEnabled
        )
        let pendingStore = overrides.pendingPurchaseStore ?? PendingPurchaseStore(
            customStoragePath: internalConfig.customStoragePath,
            scope: purchaseScope
        )
        let evidenceStore = overrides.transactionEvidenceStore ?? TransactionEvidenceStore(
            customStoragePath: internalConfig.customStoragePath,
            scope: purchaseScope
        )
        let ownershipStore = overrides.purchaseAccountOwnershipStore ?? PurchaseAccountOwnershipStore(
            customStoragePath: internalConfig.customStoragePath,
            scope: purchaseScope
        )

        // Late-bound closure bridges TransactionObserver <-> FeatureService reconciling state cleanly.
        let featureServiceBox = LateBoundActorBox<FeatureService>()
        let transactionObserverBox = LateBoundActorBox<TransactionObserver>()

        let transactionObserver = TransactionObserver(
            syncCoordinator: syncCoordinator,
            identity: identity,
            settings: runtimeSettings,
            scope: purchaseScope,
            evidenceStore: evidenceStore,
            ownershipStore: ownershipStore,
            recoverySources: overrides.transactionRecoverySources ?? LiveStoreTransactionRecoverySources(),
            dateProvider: dateProvider,
            testStoreEnabled: configuration.testStoreEnabled,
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

        let suppressBackground = internalConfig.suppressBackgroundWork
        let runner = configuration.nuxExperiences
        self.lifecycleObserver = NuxieLifecycleObserver(
            appLifecycleTracker: lifecycleTracker,
            onForeground: {
                Task {
                    if let runner {
                        await MainActor.run { runner.presence(here: true) }
                    }
                    if !suppressBackground {
                        await syncCoordinator.startForeground()
                        await transactionObserver.recoverAndFlush()
                    }
                }
            },
            onBackground: {
                Task {
                    if let runner {
                        await MainActor.run { runner.presence(here: false) }
                    }
                    await syncCoordinator.stopForeground()
                }
            }
        )

        // Frame-0 synchronous FeatureInfo hydration when cached facts exist on disk!
        hydrateFeatureInfoSynchronously(from: initialSnapshot, identityGeneration: identity.snapshot().personGeneration)
    }

    /// Starts live feature observation, StoreKit recovery, foreground sync presence, and Nux runner.
    func start() {
        let suppressBackground = configuration.internalConfiguration.suppressBackgroundWork
        let initialSnapshot = self.initialSnapshot
        let runner = configuration.nuxExperiences

        // Start FeatureService live observation + deadline timer.
        Task {
            await features.start(initialSnapshot: initialSnapshot)
        }

        // Start StoreKit observer + recovery.
        Task {
            await transactionObserver.start(runInitialRecovery: !suppressBackground)
        }

        // Start Nux runner + cache-first publication hydration!
        if let runner {
            let services = nuxExperienceServices()
            let person = identity.snapshot().personGeneration
            let defaultEnv = syncCoordinator.defaultPublicationEnvironment
            let cachedSnapshot = initialSnapshot

            let obsTask = Task { [weak self] in
                await MainActor.run {
                    runner.presence(here: true)
                    runner.personIs(person)
                }
                await runner.begin(services)

                // Zero-latency cold start: deliver cached `published` immediately before any network call!
                if let self, let cachedPub = cachedSnapshot.published {
                    await self.deliverPublications(cachedPub, assetBase: cachedSnapshot.assetBaseUrl, to: runner, defaultEnv: defaultEnv)
                }

                // Observe live publication updates from SyncCoordinator.
                guard let self else { return }
                let stream = await self.syncCoordinator.stateUpdates(replayCurrent: false)
                var lastDeliveredTag = cachedSnapshot.published?.tag
                for await snap in stream {
                    guard !Task.isCancelled else { break }
                    if let pub = snap.published, pub.tag != lastDeliveredTag {
                        lastDeliveredTag = pub.tag
                        await self.deliverPublications(pub, assetBase: snap.assetBaseUrl, to: runner, defaultEnv: defaultEnv)
                    }
                }
            }
            runnerStateLock.withLock {
                runnerObservationTask = obsTask
            }
        }

        // Start app lifecycle observer + foreground presence.
        lifecycleObserver.start(emitLaunchEvents: !suppressBackground)

        if !suppressBackground {
            Task {
                await syncCoordinator.startForeground()
            }
            // Fresh install optimization: race fast Edge `GET /v1/published` in parallel with initial
            // `/v1/sync` so Nux plans/views start warming in ~20-50ms instead of waiting on origin Postgres!
            if initialSnapshot.published == nil {
                let pubTask = Task { [weak self] in
                    guard let self else { return }
                    _ = try? await self.syncCoordinator.fetchPublished()
                }
                runnerStateLock.withLock {
                    bootstrapPublishedTask = pubTask
                }
            }
        }
    }

    /// Cleanly tears down all background loops, observers, Nux runner, and SQLite handles.
    func shutdown() async {
        lifecycleObserver.stop()
        let (obsTask, pubTask): (Task<Void, Never>?, Task<Void, Never>?) = runnerStateLock.withLock {
            let pair = (runnerObservationTask, bootstrapPublishedTask)
            runnerObservationTask = nil
            bootstrapPublishedTask = nil
            return pair
        }
        obsTask?.cancel()
        pubTask?.cancel()

        await syncCoordinator.stopForeground()
        await features.stop()
        await transactionObserver.stop()
        if let runner = configuration.nuxExperiences {
            await runner.end()
        }
        await syncStore.close()
    }

    func nextNuxAdmission() -> UInt64 {
        runnerStateLock.withLock {
            nuxAdmissionCounter &+= 1
            return nuxAdmissionCounter
        }
    }

    // MARK: - Helpers

    private func deliverPublications(
        _ published: SyncPublished,
        assetBase: URL?,
        to runner: any NuxExperienceRunner,
        defaultEnv: String
    ) async {
        let resolvedBase = assetBase
            ?? published.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin)
            ?? configuration.apiEndpoint
        let publications = published.experiences.compactMap {
            NuxPublication(syncEntry: $0, defaultEnvironment: defaultEnv)
        }
        let person = identity.snapshot().personGeneration
        let admission = nextNuxAdmission()
        await runner.profile(publications, assetBase: resolvedBase, person: person, admission: admission)
    }

    private func hydrateFeatureInfoSynchronously(from snapshot: SyncStateSnapshot, identityGeneration: UInt64) {
        guard !snapshot.isTombstoned,
              let facts = snapshot.facts,
              snapshot.distinctId == nil || snapshot.distinctId == identity.getDistinctId()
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

    private static func readInitialStateSynchronously(from store: SyncStore) -> (SyncInstallState, SyncStateSnapshot) {
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = SynchronizedResultBox<(SyncInstallState, SyncStateSnapshot)>()
        Task.detached(priority: .userInitiated) {
            let install = await store.installState()
            let state = await store.snapshot()
            resultBox.set((install, state))
            semaphore.signal()
        }
        semaphore.wait()
        return resultBox.get()!
    }
}

private final class LateBoundActorBox<T: AnyObject & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ value: T) { lock.withLock { self.value = value } }
    func get() -> T? { lock.withLock { value } }
}

private final class SynchronizedResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ value: T) { lock.withLock { self.value = value } }
    func get() -> T? { lock.withLock { value } }
}
