import Foundation
import NuxieRuntime

/// Explicit service overrides for tests. Any nil field builds the real
/// implementation. This is the only injection seam — there is no service
/// locator.
struct NuxieCoreOverrides {
  var dateProvider: DateProviderProtocol?
  var sleepProvider: SleepProviderProtocol?
  var api: NuxieApiProtocol?
  var identity: IdentityServiceProtocol?
  var eventLog: EventLogProtocol?
  var experiences: ExperienceServiceProtocol?
  var profile: ProfileServiceProtocol?
  var featureInfo: FeatureInfo?
  var featureUseCommandStore: FeatureUseCommandStoring?
  var features: FeatureServiceProtocol?
  var experiencePresentation: ExperiencePresentationServiceProtocol?
  var journeys: (any JourneyServiceProtocol)?
  var productService: ProductService?
  var transactionObserver: TransactionObserverProtocol?
  var transactionRecoverySources: StoreTransactionRecoverySources?
  var pendingPurchaseStore: PendingPurchaseStoreProtocol?
  var purchaseAccountOwnershipStore: PurchaseAccountOwnershipStoreProtocol?
  var transactionService: TransactionService?
  var userTransitions: UserTransitionCoordinator?
  var systemEvents: SystemEventSink?
  var localeProvider: LocaleIdentifierProviding?
  var purchaseSettings: PurchaseSettingsProviding?
  var presentationTrace: ExperiencePresentationTraceRecording?
  var journeyPresentation: (any JourneyPresenting)?
  /// Explicit test-host control for presentation diagnostics.
  var presentationDiagnosticsEnabled: Bool?
  /// Suspends background Experience preparation for deterministic tests and
  /// qualification trials. Show-time triggers still join, jump, or fill the
  /// prepared-release store.
  var experiencePreparationSuspended: Bool?
  /// Qualification-only correlation installed before lifecycle restoration.
  /// The ordinary event and Journey lanes remain the execution authority.
  var qualificationPresentationAttempt: ExperiencePresentationAttempt?
  var restoredJourneyPresentationAttempt: ExperiencePresentationAttempt?
  /// Test seam for Test Store admission; `nil` uses how the SDK was compiled.
  var debugBuild: Bool?

  init(presentationDiagnosticsEnabled: Bool? = nil) {
    self.presentationDiagnosticsEnabled = presentationDiagnosticsEnabled
  }
}

/// How the SDK was compiled. A Swift package compiles in the app's build
/// configuration, so Release, TestFlight and App Store builds are not debug.
enum NuxieBuild {
#if DEBUG
  static let isDebug = true
#else
  static let isDebug = false
#endif
}

/// Composition root (cleanup Phase 4c). `NuxieSDK.setup` builds exactly one
/// `NuxieCore` per configuration; it constructs the object graph directly in
/// explicit dependency order — leaves first, then the event cluster the rest
/// of the graph observes, then the decision/services layer.
// @unchecked Sendable: every stored property is an immutable `let` assigned
// once during init; the referenced services manage their own thread safety.
final class NuxieCore: @unchecked Sendable {
  let configuration: NuxieSetupConfiguration
  let runtimeSettings: NuxieRuntimeSettings

  let dateProvider: DateProviderProtocol
  let sleepProvider: SleepProviderProtocol
  let api: NuxieApiProtocol
  let identity: IdentityServiceProtocol
  let eventLog: EventLogProtocol
  let experiences: ExperienceServiceProtocol
  let journeyProfiles: JourneyProfileCatalog
  let journeys: (any JourneyServiceProtocol)?
  let profile: ProfileServiceProtocol
  let featureInfo: FeatureInfo
  let featureUseCommands: FeatureUseCommandQueue
  let features: FeatureServiceProtocol
  let experiencePresentation: ExperiencePresentationServiceProtocol
  let journeyPresentation: any JourneyPresenting
  let productService: ProductService
  let transactionObserver: TransactionObserverProtocol
  let transactionService: TransactionService
  let userTransitions: UserTransitionCoordinator
  let systemEvents: SystemEventSink
  let presentationTrace: ExperiencePresentationTraceRecording
  let journeyPresentationTrace: JourneyPresentationTraceCoordinator
  /// This install's own id for Nux ([`NuxInstall`]), read once as the SDK
  /// sets up when the app set a Nux runner, and none otherwise.
  let nuxInstall: UUID?

  init(
    configuration: NuxieSetupConfiguration,
    runtimeSettings: NuxieRuntimeSettings,
    appActionHandler: @escaping @MainActor @Sendable (AppAction) -> Void = { _ in },
    overrides: NuxieCoreOverrides = .init()
  ) {
    self.configuration = configuration
    self.runtimeSettings = runtimeSettings

    let internalConfiguration = configuration.internalConfiguration
    let nuxInstall = configuration.nuxExperiences == nil
      ? nil
      : NuxInstall.id(in: NuxInstall.directory(storagePath: internalConfiguration.customStoragePath))
    let dateProvider = overrides.dateProvider ?? SystemDateProvider()
    let sleepProvider = overrides.sleepProvider ?? SystemSleepProvider()
    let presentationTrace = overrides.presentationTrace
      ?? DisabledExperiencePresentationTrace()
    let journeyPresentationTrace = JourneyPresentationTraceCoordinator(
      recorder: presentationTrace,
      qualificationAttempt: overrides.qualificationPresentationAttempt,
      restoredAttempt: overrides.restoredJourneyPresentationAttempt
    )
    let api = overrides.api ?? NuxieApi(
      apiKey: configuration.apiKey,
      baseURL: configuration.apiEndpoint,
      useGzipCompression: false,
      urlSession: internalConfiguration.urlSession
    )
    let identity = overrides.identity
      ?? IdentityService(customStoragePath: internalConfiguration.customStoragePath)
    let eventLog = overrides.eventLog ?? EventLog(
      identity: identity,
      dateProvider: dateProvider,
      apiClient: api,
      conversionCaptureScope: ProfileStorageScope(apiKey: configuration.apiKey, environment: configuration.environment).cacheSubdirectory
    )
    // Deferred references break the two construction cycles in the graph
    // (experiences → transactionService → observer → features → profile → experiences,
    // and observer ↔ transactionService). The box is set at the end of init
    // and only read after init completes.
    let builtTransactionService = LateBound<TransactionService>()
    let builtTransactionObserver = LateBound<TransactionObserverProtocol>()
    let builtFeatureService = LateBound<FeatureServiceProtocol>()
    let systemEvents = overrides.systemEvents ?? EventLogSystemEventSink(events: eventLog)
    let localeProvider = overrides.localeProvider ?? runtimeSettings
    let purchaseSettings = overrides.purchaseSettings ?? runtimeSettings

    let productService = overrides.productService ?? ProductService()
    let introEligibilityTokenProvider = AppStoreIntroEligibilityTokenProvider(
      api: api
    )
    let introEligibilityOverrideHealth = IntroEligibilityOverrideHealth()
    let authorizationKeys: [JourneyPackageAuthorizationKey]
    do {
      authorizationKeys = try JourneyTrustRoots.keys(
        for: configuration.environment
      )
    } catch {
      LogError("Experience package trust roots unavailable: \(error)")
      authorizationKeys = []
    }
    let releasePaths = JourneyReleaseStoragePaths.resolve(
      customStoragePath: internalConfiguration.customStoragePath,
      cachesDirectory: FileManager.default.urls(
        for: .cachesDirectory,
        in: .userDomainMask
      ).first ?? FileManager.default.temporaryDirectory,
      applicationSupportDirectory: FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
      ).first
    )
    let highWaterStore: any JourneyReleaseHighWaterStore
    if let admissionDirectory = releasePaths.admission {
      do {
        highWaterStore = try PersistentJourneyReleaseHighWaterStore(
          directory: admissionDirectory
        )
      } catch {
        LogError("Journey release replay store unavailable: \(error)")
        highWaterStore = UnavailableJourneyReleaseHighWaterStore()
      }
    } else {
      LogError("Journey release replay store unavailable: Application Support directory missing")
      highWaterStore = UnavailableJourneyReleaseHighWaterStore()
    }
    let releaseStore = JourneyReleaseAcquisitionStore(
      cacheDirectory: releasePaths.objects,
      urlSession: internalConfiguration.urlSession ?? .shared
    )
    let journeyProfiles = JourneyProfileCatalog(
      authorizationKeys: authorizationKeys,
      supportedRuntime: JourneyReleaseRuntime.supported(
        environment: configuration.environment,
        testing: internalConfiguration
      ),
      highWaterStore: highWaterStore
    )
    let profileStorageScope = ProfileStorageScope(
      apiKey: configuration.apiKey,
      environment: configuration.environment
    )
    let experiences = overrides.experiences ?? ExperienceService(
      productService: productService,
      introEligibilityTokenProvider: introEligibilityTokenProvider,
      introEligibilityOverrideHealth: introEligibilityOverrideHealth,
      eventLog: eventLog,
      transactionServiceProvider: { builtTransactionService.get() },
      systemEventSink: systemEvents,
      releaseStore: releaseStore,
      presentationDiagnosticsEnabled:
        internalConfiguration.presentationDiagnosticsEnabled
          || (overrides.presentationDiagnosticsEnabled
            ?? (overrides.presentationTrace != nil)),
      testStoreEnabled: configuration.testStoreEnabled,
      automaticPreparation: ExperienceService.defaultAutomaticPreparation
        && overrides.experiencePreparationSuspended != true,
      videoDecoderPoolProvider: { ExperienceVideoDecoderPool.shared }
    )
    let defaultExperiencePresentation = ExperiencePresentationService(
      windowProvider: nil,
      experiences: experiences,
      eventLog: eventLog,
      identity: identity
    )
    let experiencePresentation = overrides.experiencePresentation
      ?? defaultExperiencePresentation
    let journeyPresentation = overrides.journeyPresentation
      ?? defaultExperiencePresentation
    let journeys: (any JourneyServiceProtocol)?
    if let override = overrides.journeys {
      journeys = override
    } else if let timezones = SignedTimezoneBundle.installed {
      journeys = JourneyService(
        identity: identity,
        events: eventLog,
        dateProvider: dateProvider,
        sleepProvider: sleepProvider,
        journalDirectory: releasePaths.admission,
        // The profile transport supplies the stable authenticated app scope.
        // The publishable key is rotatable and must not address durable runs.
        storageScope: nil,
        responseSaveDelivery: releasePaths.admission.map {
          JourneyResponseSaveDelivery(directory: $0, transport: api, clock: dateProvider, sleeper: sleepProvider)
        },
        featureAccess: { featureId in
          await builtFeatureService.get().getForJourney(featureId: featureId, resolveUnknown: false)
        },
        offerFeatureAccess: { featureId in
          await builtFeatureService.get().getForJourney(featureId: featureId, resolveUnknown: true)
        },
        storeEntitlements: {
          guard !configuration.testStoreEnabled else { return [] }
          return await builtTransactionObserver.get().currentEntitledStoreProductIds()
        },
        dispatcher: JourneyEffectDispatcher(
          identity: identity,
          events: eventLog,
          appActionHandler: appActionHandler
        ),
        presenter: journeyPresentation,
        prepareNativeValues: { values, release, delivery, artifacts in
          try await releaseStore.prepareRunValues(values, release: release, delivery: delivery, pinnedArtifacts: artifacts)
        },
        presentationTrace: journeyPresentationTrace,
        pinnedReleaseAuthenticator: { entry, reference in
          try await journeyProfiles.authenticatePinnedRelease(
            entry,
            reference: reference
          )
        },
        timezones: timezones
      )
    } else {
      LogError("Journey runtime unavailable: signed timezone bundle missing")
      journeys = nil
    }
    let profile = overrides.profile ?? ProfileService(
      identity: identity,
      api: api,
      experiences: experiences,
      journeyProfiles: journeyProfiles,
      journeyRuntime: journeys,
      nuxExperiences: configuration.nuxExperiences,
      nuxInstall: nuxInstall,
      dateProvider: dateProvider,
      localeProvider: localeProvider,
      storageScope: profileStorageScope,
      customStoragePath: internalConfiguration.customStoragePath
    )
    let featureInfo = overrides.featureInfo ?? FeatureInfo()
    let projectionPublicationEpoch = UUID()
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        featureInfo.beginOptimisticProjectionPublication(
          epoch: projectionPublicationEpoch,
          distinctId: identity.getDistinctId()
        )
      }
    } else {
      DispatchQueue.main.sync {
        featureInfo.beginOptimisticProjectionPublication(
          epoch: projectionPublicationEpoch,
          distinctId: identity.getDistinctId()
        )
      }
    }
    let appIdentifier = Bundle.main.bundleIdentifier ?? "nuxie.unidentified-host-app"
    let purchaseStorageScope = PurchaseStorageScope(
      appIdentifier: appIdentifier,
      apiKey: configuration.apiKey,
      testStoreEnabled: configuration.testStoreEnabled
    )
    let features = overrides.features ?? FeatureService(
      api: api,
      identity: identity,
      profile: profile,
      dateProvider: dateProvider,
      featureInfo: featureInfo,
      cacheTTL: internalConfiguration.featureCacheTTL
    )
    let featureUseCommands = FeatureUseCommandQueue(
      api: api,
      identity: identity,
      eventLog: eventLog,
      featureInfo: featureInfo,
      dateProvider: dateProvider,
      store: overrides.featureUseCommandStore ?? FeatureUseCommandStore(
        customStoragePath: internalConfiguration.customStoragePath,
        appIdentifier: appIdentifier,
        environment: configuration.environment
      ),
      features: features,
      historyScope: ProfileStorageScope(apiKey: configuration.apiKey, environment: configuration.environment).cacheSubdirectory,
      retrySleep: sleepProvider
    )
    builtFeatureService.set(features)

    let transactionObserver = overrides.transactionObserver ?? TransactionObserver(
      api: api,
      features: features,
      identity: identity,
      settings: purchaseSettings,
      eventSink: systemEvents,
      transactionServiceProvider: { builtTransactionService.get() },
      evidenceStore: TransactionEvidenceStore(
        customStoragePath: internalConfiguration.customStoragePath,
        scope: purchaseStorageScope
      ),
      descriptorAllowanceProvider: { evidence in
        // A Nux Experience's purchase unlocks nothing early: its access is
        // what the server answers.
        if case .nux? = evidence.commercialContext?.offer { return nil }
        return await experiences.optimisticEntitlementAllowances(
          releaseDescriptorSHA256: evidence.commercialContext?
            .release?.descriptorSHA256,
          productId: evidence.commercialContext?.productId,
          storeProductId: evidence.productId
        )
      },
      projectionPublisher: { evidence, allowances, distinctId, generation in
        await MainActor.run {
          featureInfo.replaceOptimisticProjection(
            evidence: evidence,
            descriptorAllowances: allowances,
            distinctId: distinctId,
            publicationEpoch: projectionPublicationEpoch,
            publicationGeneration: generation
          )
        }
      },
      purchaseStorageScope: purchaseStorageScope,
      dateProvider: dateProvider,
      recoverySources: overrides.transactionRecoverySources,
      // The server's answer to a purchase can change what the customer
      // holds; their profile, fetched again, is their access.
      refreshProfile: { [identity] distinctId in
        guard identity.getDistinctId() == distinctId else { return }
        do {
          _ = try await profile.refetchProfile(distinctId: distinctId)
        } catch {
          LogDebug("Profile refresh after a purchase answer failed: \(error)")
          return
        }
        await features.syncFeatureInfo()
      }
    )
    builtTransactionObserver.set(transactionObserver)
    let pendingPurchaseStore = overrides.pendingPurchaseStore ?? PendingPurchaseStore(
      customStoragePath: internalConfiguration.customStoragePath,
      scope: purchaseStorageScope
    )
    let accountOwnershipStore = overrides.purchaseAccountOwnershipStore
      ?? PurchaseAccountOwnershipStore(
        customStoragePath: internalConfiguration.customStoragePath,
        scope: purchaseStorageScope
      )
    let testStore: (any NuxieTestStorePurchasing)? = configuration.testStoreEnabled
      ? NuxieTestStore(granting: api)
      : nil
    let transactionService = overrides.transactionService ?? TransactionService(
      productService: productService,
      transactionObserver: transactionObserver,
      pendingPurchaseStore: pendingPurchaseStore,
      accountOwnershipStore: accountOwnershipStore,
      dateProvider: dateProvider,
      settings: purchaseSettings,
      eventSink: systemEvents,
      purchaseStorageScope: purchaseStorageScope,
      identityService: identity,
      introEligibilityTokenProvider: introEligibilityTokenProvider,
      introEligibilityOverrideHealth: introEligibilityOverrideHealth,
      featureService: features,
      testStore: testStore,
      activeProductEvidenceAuthority: { storeProductId in
        await experiences.purchaseEvidenceAuthority(
          storeProductId: storeProductId
        )
      }
    )
    builtTransactionService.set(transactionService)
    experiences.setProductAuthorityChangeHandler { [weak transactionObserver] in
      guard let transactionObserver else { return }
      Task { [weak transactionObserver] in
        await transactionObserver?.retryAfterProfileReady()
      }
    }
    let userTransitions = overrides.userTransitions ?? UserTransitionCoordinator(
      profile: profile,
      eventLog: eventLog,
      features: features,
      experiences: experiences,
      journeys: journeys,
      identity: identity
    )

    self.dateProvider = dateProvider
    self.sleepProvider = sleepProvider
    self.api = api
    self.identity = identity
    self.eventLog = eventLog
    self.experiences = experiences
    self.journeyProfiles = journeyProfiles
    self.journeys = journeys
    self.profile = profile
    self.nuxInstall = nuxInstall
    self.featureInfo = featureInfo
    self.featureUseCommands = featureUseCommands
    self.features = features
    self.experiencePresentation = experiencePresentation
    self.journeyPresentation = journeyPresentation
    self.productService = productService
    self.transactionObserver = transactionObserver
    self.transactionService = transactionService
    self.userTransitions = userTransitions
    self.systemEvents = systemEvents
    self.presentationTrace = presentationTrace
    self.journeyPresentationTrace = journeyPresentationTrace
  }

  convenience init(
    configuration: NuxieConfiguration,
    appActionHandler: @escaping @MainActor @Sendable (AppAction) -> Void = { _ in },
    overrides: NuxieCoreOverrides = .init()
  ) {
    self.init(
      configuration: NuxieSetupConfiguration(configuration),
      runtimeSettings: NuxieRuntimeSettings(configuration: configuration),
      appActionHandler: appActionHandler,
      overrides: overrides
    )
  }
}
