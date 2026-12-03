import Foundation
import NuxieRuntime

/// Main entry point for the Nuxie SDK
// @unchecked Sendable: all lifecycle state is isolated by
// SerializedSDKLifecycle. The public delegate retains its existing weak
// callback-slot semantics, and referenced SDK services own their isolation.
public final class NuxieSDK: @unchecked Sendable {

  /// Shared singleton instance
  public static let shared = NuxieSDK()

  /// Private initializer to enforce singleton pattern
  private init() {
  }

  private let sdkLifecycle = SerializedSDKLifecycle<NuxieSDKRun>()

  /// Immutable configuration snapshot for the current run.
  var configuration: NuxieSetupConfiguration? {
    sdkLifecycle.snapshot()?.graph.configuration
  }

  /// Delegate for receiving SDK callbacks
  public weak var delegate: NuxieDelegate?

  /// Whether the SDK has been configured
  public var isSetup: Bool {
    let isRunning = sdkLifecycle.isRunning
    if !isRunning {
      LogWarning("SDK not configured. Call setup() first.")
    }
    return isRunning
  }

  // MARK: - Private Properties

private func runningOperation() -> SerializedSDKLifecycle<NuxieSDKRun>.Operation? {
    guard let operation = sdkLifecycle.beginOperation() else {
      LogWarning("SDK not configured. Call setup() first.")
      return nil
    }
    return operation
  }

  /// Composition root built by setup. Internal test hosts may inspect the
  /// currently running graph, but production operations hold a lifecycle
  /// lease for their whole call.
  var core: NuxieCore? {
    sdkLifecycle.snapshot()?.graph.core
  }

  /// Reads the live native form answers of an existing run for qualification.
  /// Returns nil for an unavailable run or a different identity. Does not create,
  /// prepare, save, or advance a run. The result is a JSON object keyed by form.
  @_spi(Testing)
  public func liveFormAnswersJSON(runID: String, distinctId: String) async throws -> Data? {
    guard let operation = runningOperation() else { return nil }
    defer { operation.finish() }
    guard let journeys = operation.graph.core.journeys as? JourneyService else { return nil }
    return try await journeys.liveFormAnswersJSON(runID: runID, owner: distinctId)
  }

  // MARK: - Setup

  /// Setup the SDK (must be called before any other methods)
  /// - Parameter configuration: Configuration object
  /// - Throws: NuxieError if configuration is invalid
  public func setup(with configuration: NuxieConfiguration) throws {
    try setup(
      with: configuration,
      overrides: .init(presentationDiagnosticsEnabled: false)
    )
  }

  /// Internal seam: tests inject mock services through `overrides`.
  internal func setup(
    with configuration: NuxieConfiguration,
    overrides: NuxieCoreOverrides,
    facadeTaskStartBarrier: (@Sendable () async -> Void)? = nil
  ) throws {
    // Validate configuration
    guard !configuration.apiKey.isEmpty else {
      throw NuxieError.invalidConfiguration("API key cannot be empty")
    }

    if configuration.testStoreEnabled {
#if !os(iOS)
      throw NuxieError.invalidConfiguration(
        "testStoreEnabled is supported only on iOS"
      )
#else
      // The key's mode selects test content on any service, so the Test
      // Store needs only a test key. A release build (TestFlight and the App
      // Store included) refuses it, so it can never reach customers.
      guard configuration.apiKey.hasPrefix("pk_test_") else {
        throw NuxieError.invalidConfiguration(
          "testStoreEnabled requires a pk_test_ API key"
        )
      }
      guard overrides.debugBuild ?? NuxieBuild.isDebug else {
        throw NuxieError.invalidConfiguration(
          "testStoreEnabled requires a debug build"
        )
      }
#endif
    }

    let setupConfiguration = NuxieSetupConfiguration(configuration)
    try NuxieConfigurationValidator.validate(
      setupConfiguration.internalConfiguration
    )
#if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
    ExperienceRuntimeFontFallbackProvider.install()
#endif
    let runtimeSettings = NuxieRuntimeSettings(
      localeIdentifier: configuration.localeIdentifier,
      purchaseDelegate: configuration.purchaseDelegate,
      purchaseHandlingMode: configuration.purchaseHandlingMode
    )

    let installed = sdkLifecycle.install {
      // Configure logger only for the graph that wins installation.
      NuxieLogger.shared.configure(
        logLevel: setupConfiguration.logLevel,
        enableConsoleLogging: setupConfiguration.enableConsoleLogging,
        redactSensitiveData: setupConfiguration.redactSensitiveData
      )

      // Build the composition root: the whole object graph, in explicit
      // dependency order. The facade's stable FeatureInfo instance rides in
      // unless a test injected its own.
      var overrides = overrides
      if overrides.featureInfo == nil { overrides.featureInfo = featureInfoInstance }
      let core = NuxieCore(
        configuration: setupConfiguration,
        runtimeSettings: runtimeSettings,
        appActionHandler: { [weak self] action in
          self?.deliverAppAction(action)
        },
        overrides: overrides
      )
      let eventLog = core.eventLog
      let journeyService = core.journeys
      let journeyAdmission = eventLog.reserveCommittedAdmission {
        [weak journeyService] in
        journeyService?.eventAdmissionGeneration()
      }

      // Start the lifecycle coordinator over the built graph. It always owns
      // automatic lifecycle events; customers can filter them with beforeSend.
      let lifecycleTracker = AppLifecycleTracker(eventSink: core.systemEvents)
      let lifecycleCoordinator = NuxieLifecycleCoordinator(
        lifecycleTracker: lifecycleTracker,
        journeys: core.journeys,
        eventLog: core.eventLog,
        profile: core.profile,
        experiences: core.experiences,
        experiencePresentation: core.experiencePresentation,
        journeyPresentation: core.journeyPresentation,
        features: core.features,
        nux: setupConfiguration.nuxExperiences
      )
      lifecycleCoordinator.start()

      // Initialize event system. The journey router subscribes to committed
      // events BEFORE the log opens — capture commands buffer until configure
      // finishes, so the subscriber observes every committed event.
      LogDebug("Setting up event system...")

      let eventSystemSetupTask = Task {
        guard !Task.isCancelled else { return }
        await eventLog.subscribeAcknowledgingCommitted(
          reservation: journeyAdmission
        ) { [weak journeyService] event, admittedProfileGeneration in
          await journeyService?.handleEvent(
            event,
            admittedProfileGeneration: admittedProfileGeneration
          ) ?? false
        }
        await eventLog.subscribeForwarding(
          when: { [weak self] in self?.delegate != nil }
        ) { [weak self] durable in
          await self?.deliverForwardedActivity(durable)
        }
        if let nuxExperiences = setupConfiguration.nuxExperiences {
          await nuxExperiences.begin(core.nuxExperienceServices())
          // Who is here now, read on the main actor, where identity changes,
          // so no change falls between the read and the telling.
          await MainActor.run {
            NuxieSDK.tellNux(core, whoIsHere: core.identity.distinctIdAndPerson().person)
          }
          // Each event comes with the person and the time `track` captured
          // it for, read with its distinct ID as it was tracked, and a Nux
          // Experience's own track with the person and moment it was made
          // for (`NuxieTrackService`). One tracked for a distinct ID named
          // by its caller, or captured any other way, comes with none and
          // starts nothing.
          await eventLog.subscribeCaptured { event, capture in
            guard let capture else { return }
            await nuxExperiences.offer(NuxEvent(event, capture: capture))
          }
        }
        // Prepare the journal before buffered captures can route, then open
        // EventLog before recovery replays or emits durable lifecycle events.
        // Waiting for recovery before configure would deadlock a warm start.
        await journeyService?.prepareForEvents()
        do {
          try await eventLog.configure(configuration: setupConfiguration)
          await journeyService?.initialize()
          if setupConfiguration.internalConfiguration.suppressBackgroundWork {
            await journeyService?.finishStartupRouting()
          }
          LogDebug("Event system setup complete")
        } catch {
          LogError("Event system setup failed: \(error)")
        }
      }

      var featureInfoDelegateTask: Task<Void, Never>?
      var profilePrefetchTask: Task<Void, Never>?
      var transactionObserverTask: Task<Void, Never>?
      var featureCommandRecoveryTask: Task<Void, Never>?

      if !setupConfiguration.internalConfiguration.suppressBackgroundWork {
        // Wire up FeatureInfo delegate callback
        featureInfoDelegateTask = Task { @MainActor in
          guard !Task.isCancelled else { return }
          let featureInfo = core.featureInfo
          featureInfo.onFeatureChange = { [weak self] featureId, oldValue, newValue in
            self?.delegate?.featureAccessDidChange(featureId, from: oldValue, to: newValue)
          }
        }

        // Fetch initial profile data and sync feature info
        profilePrefetchTask = Task {
          await Self.runProfilePrefetch(
            refetch: { _ = try await core.profile.refetchProfile() },
            recoverProfileDependentState: {},
            syncFeatures: { await core.features.syncFeatureInfo() }
          )
          await core.journeys?.finishStartupRouting()
        }

        // Start transaction observer to sync StoreKit 2 purchases with backend
        transactionObserverTask = Task {
          guard !Task.isCancelled else { return }
          await core.transactionObserver.startListening()
        }
        let eventSetup = eventSystemSetupTask
        let profilePrefetch = profilePrefetchTask
        featureCommandRecoveryTask = Task {
          await eventSetup.value
          await profilePrefetch?.value
          guard !Task.isCancelled else { return }
          await core.featureUseCommands.recover()
        }
      }

      return NuxieSDKRun(
        configuration: setupConfiguration,
        core: core,
        lifecycleCoordinator: lifecycleCoordinator,
        eventSystemSetupTask: eventSystemSetupTask,
        featureInfoDelegateTask: featureInfoDelegateTask,
        profilePrefetchTask: profilePrefetchTask,
        transactionObserverTask: transactionObserverTask,
        featureCommandRecoveryTask: featureCommandRecoveryTask,
        facadeTaskStartBarrier: facadeTaskStartBarrier
      )
    }

    guard installed else {
      LogWarning("SDK already configured. Skipping setup.")
      return
    }

    LogInfo("Setup completed with API key: \(NuxieLogger.shared.logAPIKey(setupConfiguration.apiKey))")
  }

  @MainActor
  func deliverAppAction(_ action: AppAction) {
    delegate?.nuxie(self, didRequestAppAction: action)
  }

  private func deliverForwardedActivity(_ durable: DurableForwardingEvent) async {
    // Keep curation and the public envelope unallocated when no observer is
    // attached. A delegate attached later receives only subsequent activity.
    guard delegate != nil else { return }
    guard let activity = ActivityCuration.activity(
      internalName: durable.event.forwardingName,
      properties: durable.event.properties
    ) else { return }
    let info = NuxieActivityInfo(
      id: durable.event.id,
      timestamp: ActivityCuration.timestamp(durable.event),
      receivedAt: durable.receivedAt,
      activity: activity,
      customerId: durable.event.distinctId,
      identityIsCurrent: durable.identityIsCurrent
    )
    await MainActor.run { [weak self] in
      self?.delegate?.nuxieDidEmit(info)
    }
  }

  /// Manually shut down the SDK and clean up resources
  /// This is typically not needed as the singleton will clean up automatically
  public func shutdown() async {
    await sdkLifecycle.shutdown(beforeDraining: { run in
      let core = run.core

      // Close NotificationCenter intake before any service teardown and join
      // the one FIFO lifecycle worker so it cannot fan out into a closed graph.
      await run.lifecycleCoordinator.stop()

      let facadeTasks = run.stopAcceptingFacadeTasksAndCancel()
      // Stop recovery admission now, but join it only after admitted public
      // feature operations drain and queue closure can settle its in-flight wait.
      run.featureCommandRecoveryTask?.cancel()

      // Cancel startup callers first, then stop the observer before joining
      // those callers. A profile-prefetch caller may already be awaiting
      // purchase recovery, which only observer shutdown can cancel and settle.
      await Self.stopPurchasesAndAwaitStartupTasks(
        run.preDrainStartupTasks + facadeTasks,
        stopPurchases: { await core.transactionObserver.stopListening() }
      )
    }) { run in
      let core = run.core
      // Run queued identity transitions to completion before tearing down the
      // services they fan out to (the coordinator chain is deliberately
      // uncancellable — dropping transitions was the bug it exists to fix).
      await core.userTransitions.drain()

      // Public feature operations are lifecycle leases and have now drained.
      // Closing earlier would turn a suspended admitted call into an escaping
      // CancellationError instead of letting it finish against this graph.
      await core.featureUseCommands.close()
      await run.featureCommandRecoveryTask?.value
      await core.journeys?.shutdown()
      await core.experiences.shutdownPreparation()
      await core.eventLog.close()
      // The event log is closed and every caller of the profile channel has
      // been joined, so nothing calls the Nux runner after this.
      await core.configuration.nuxExperiences?.end()
      await core.profile.cleanupExpired()

      LogInfo("SDK shutdown completed")
    }
  }

  // MARK: - Startup tasks

  static func runProfilePrefetch(
    refetch: @escaping @Sendable () async throws -> Void,
    recoverProfileDependentState: @escaping @Sendable () async -> Void,
    syncFeatures: @escaping @Sendable () async -> Void
  ) async {
    guard !Task.isCancelled else { return }
    do {
      try await refetch()
      guard !Task.isCancelled else { return }
      await recoverProfileDependentState()
      guard !Task.isCancelled else { return }
      await syncFeatures()
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      LogWarning("Profile fetch failed: \(error)")
      await recoverProfileDependentState()
    }
  }

  static func stopPurchasesAndAwaitStartupTasks(
    _ tasks: [Task<Void, Never>],
    stopPurchases: @escaping @Sendable () async -> Void
  ) async {
    tasks.forEach { $0.cancel() }
    await stopPurchases()
    for task in tasks { await task.value }
  }

  /// Waits for the SDK-owned event and journey startup tasks. Internal test
  /// hosts use this instead of invoking service initialization a second time,
  /// which would create competing restored Journey objects for one durable ID.
  func waitForStartupTasks() async {
    guard let operation = runningOperation() else { return }
    defer { operation.finish() }
    let run = operation.graph
    await run.eventSystemSetupTask.value
  }

  // MARK: - Event API

  /// Capture an event. Committed events are evaluated by the Journey runtime
  /// in the same durable, ordered lane used by SDK-authored events.
  public func trigger(
    _ event: String,
    properties: [String: Any]? = nil
  ) {
    guard let operation = runningOperation() else { return }
    defer { operation.finish() }
    let core = operation.graph.core
    let timestamp = ExperiencePresentationTimestamp.now(
      wallClock: core.dateProvider.now()
    )
    if let correlation = core.journeyPresentationTrace.beginTrigger(
      event: event,
      at: timestamp
    ) {
      core.eventLog.track(
        event,
        properties: properties,
        userProperties: nil,
        userPropertiesSetOnce: nil,
        eventId: correlation.eventId
      )
    } else {
      core.eventLog.track(
        event,
        properties: properties,
        userProperties: nil,
        userPropertiesSetOnce: nil
      )
    }
  }

  // MARK: - User Management
  
  /// Identify the current user with optional properties
  /// - Parameters:
  ///   - distinctId: Unique user identifier
  ///   - userProperties: Properties to set on the user profile (mapped to $set)
  ///   - userPropertiesSetOnce: Properties to set once on the user profile (mapped to $set_once)
  public func identify(
    _ distinctId: String,
    userProperties: [String: Any]? = nil,
    userPropertiesSetOnce: [String: Any]? = nil
  ) {
    guard let operation = runningOperation() else { return }
    let run = operation.graph
    let core = run.core
    
    let identityService = core.identity
    let eventLog = core.eventLog

    let hasUserProperties = userProperties != nil || userPropertiesSetOnce != nil
    let userPropertiesBox = UncheckedSendable(userProperties)
    let userPropertiesSetOnceBox = UncheckedSendable(userPropertiesSetOnce)
    let admission = IdentityPublicationAdmission()

    // Enqueue and capture are synchronous, callback-free admission steps. They
    // must precede the projection publication (the only reentrant step), so a
    // nested identify/reset cannot supersede either transition's durable work.
    let publication = UncheckedSendable<@MainActor (IdentityTransition) -> Void>(
      { transition in
        let oldDistinctId = transition.previous.distinctId
        let wasIdentified = transition.previous.isIdentified
        let currentDistinctId = transition.current.distinctId
        let hasDifferentDistinctId = currentDistinctId != oldDistinctId

        // Serialized, uncancellable transition across all per-user state
        // (anonymous-event migration included). A rapid second identify() or
        // reset() queues behind this one instead of cancelling it mid-fan-out.
        if hasDifferentDistinctId {
          core.userTransitions.enqueue(
            UserTransitionCoordinator.Transition(
              kind: .identify,
              from: oldDistinctId,
              to: currentDistinctId,
              migrateEvents: !wasIdentified
            ))
          admission.shouldLaunchTransitionDrain = true
        }

        // Track $identify only when the user changed or there are user properties
        // to apply; a bare same-id re-identify is a no-op.
        if hasDifferentDistinctId || hasUserProperties {
          var props: [String: Any] = ["distinct_id": currentDistinctId]
          if !wasIdentified, hasDifferentDistinctId {
            props["$anon_distinct_id"] = oldDistinctId
          }
          eventLog.track(
            SystemEventNames.identify,
            properties: props,
            userProperties: userPropertiesBox.value,
            userPropertiesSetOnce: userPropertiesSetOnceBox.value
          )
          admission.shouldLaunchTransitionDrain = true
        }

        // The Nux runner hears who is here now, ahead of the queued
        // transition: another person's records end at once.
        NuxieSDK.tellNux(core, whoIsHere: core.identity.person(ifCurrent: currentDistinctId))

        // Publication is deliberately last: synchronous observers may identify
        // or reset reentrantly and supersede only this transition's currency.
        core.featureInfo.setProjectionDistinctId(currentDistinctId)
      }
    )
    let transition = mutateIdentityPublishing(
      identityService,
      .identify(distinctId),
      publication: publication
    )

    if let transition {
      LogInfo(
        "Identifying user: \(NuxieLogger.shared.logDistinctID(transition.current.distinctId))"
      )
    }

    if admission.shouldLaunchTransitionDrain {
      let launched = run.launchFacadeTask { [operation] in
        defer { operation.finish() }
        await run.core.userTransitions.drain()
        await run.core.transactionObserver.retryStoredEvidence()
      }
      if !launched {
        operation.finish()
      }
    } else {
      operation.finish()
    }
  }

  /// Reset user identity (logout).
  /// - Parameter keepAnonymousId: Keep the device's anonymous ID (default:
  ///   false — a fresh anonymous id is generated so the next user's
  ///   pre-identify events never chain to the previous person, matching
  ///   PostHog/Amplitude semantics)
  public func reset(keepAnonymousId: Bool = false) {
    guard let operation = runningOperation() else { return }
    let run = operation.graph
    let core = run.core
    
    let identityService = core.identity

    // Reset has no event capture, but its transition admission is equally
    // durable and therefore precedes the reentrant projection publication.
    let publication = UncheckedSendable<@MainActor (IdentityTransition) -> Void>(
      { transition in
        core.userTransitions.enqueue(
          UserTransitionCoordinator.Transition(
            kind: .reset,
            from: transition.previous.distinctId,
            to: transition.current.distinctId,
            migrateEvents: false
          ))

        // The Nux runner hears who is here now, ahead of the queued
        // transition: her records end at once.
        NuxieSDK.tellNux(core, whoIsHere: core.identity.person(ifCurrent: transition.current.distinctId))

        // Publication is deliberately last; supersession does not retract the
        // transition that was already admitted above.
        core.featureInfo.setProjectionDistinctId(transition.current.distinctId)
      }
    )
    _ = mutateIdentityPublishing(
      identityService,
      .reset(keepAnonymousId: keepAnonymousId),
      publication: publication
    )

    let launched = run.launchFacadeTask { [operation] in
      defer { operation.finish() }
      await run.core.userTransitions.drain()
      await run.core.transactionObserver.retryStoredEvidence()
    }
    if !launched {
      operation.finish()
    }
  }


  // MARK: - Utility

  /// Get current SDK version
  public var version: String {
    SDKVersion.current
  }

  /// Observable feature info for SwiftUI
  ///
  /// Use this in SwiftUI views for reactive updates when features change:
  /// ```swift
  /// struct MyView: View {
  ///     @ObservedObject var features = NuxieSDK.shared.features
  ///
  ///     var body: some View {
  ///         if features.isAllowed("premium_feature") {
  ///             PremiumContent()
  ///         }
  ///     }
  /// }
  /// ```
  /// One stable instance across the SDK's lifetime so SwiftUI views that
  /// captured it before setup keep observing the live object afterwards
  /// (setup passes it into the composition root).
  private let featureInfoInstance = FeatureInfo()

  @MainActor
  public var features: FeatureInfo {
    sdkLifecycle.snapshot()?.graph.core.featureInfo ?? featureInfoInstance
  }


  // MARK: - Event History (Internal use for journey evaluation)

  /// Get recent events for journey evaluation
  /// - Parameter limit: Maximum events to return (default: 100)
  /// - Returns: Array of recent events or empty array if storage unavailable
  internal func getRecentEvents(limit: Int = 100) async -> [StoredEvent] {
    guard let operation = runningOperation() else { return [] }
    defer { operation.finish() }
    return await operation.graph.core.eventLog.getRecentEvents(limit: limit)
  }

  /// Get events for the current user
  /// - Parameter limit: Maximum events to return (default: 100)
  /// - Returns: Array of user events or empty array if storage unavailable
  internal func getCurrentUserEvents(limit: Int = 100) async -> [StoredEvent] {
    guard let operation = runningOperation() else { return [] }
    defer { operation.finish() }
    let run = operation.graph
    let identityService = run.core.identity
    let eventLog = run.core.eventLog

    let distinctId = identityService.getDistinctId()
    return await eventLog.getEventsForUser(distinctId, limit: limit)
  }

  // MARK: - Private Methods



  /// Get current distinct ID (always returns a value - anonymous ID if not identified)
  /// - Returns: Distinct ID if identified, anonymous ID otherwise
  public func getDistinctId() -> String {
    guard let operation = runningOperation() else { return "" }
    defer { operation.finish() }
    // IdentityService's getDistinctId() already returns anonymous ID as fallback
    let identityService = operation.graph.core.identity
    return identityService.getDistinctId()
  }

  /// Get anonymous ID
  /// - Returns: Anonymous ID (always available)
  public func getAnonymousId() -> String {
    guard let operation = runningOperation() else { return "" }
    defer { operation.finish() }
    let identityService = operation.graph.core.identity
    return identityService.getAnonymousId()
  }

  /// Check if user is currently identified
  /// - Returns: True if user has a distinct ID, false if anonymous
  public var isIdentified: Bool {
    guard let operation = runningOperation() else { return false }
    defer { operation.finish() }
    let identityService = operation.graph.core.identity
    return identityService.isIdentified
  }

  // MARK: - Experience Presentation

  /// Dismiss the currently presented Nuxie experience, if any.
  @MainActor
  public func dismiss() async {
    guard let operation = runningOperation() else { return }
    defer { operation.finish() }
    await operation.graph.core.experiencePresentation
      .dismissCurrentExperienceFromHost()
  }

  /// Hands a link the app opened to the Experience on screen.
  /// Returns true when the Experience took it: one of its routes matched,
  /// or it has a not-found page. Returns false when no Experience is on
  /// screen, none listens for addresses, or none matched; the app then
  /// routes the link itself.
  @MainActor @discardableResult
  public func navigate(to url: URL) -> Bool {
    guard let operation = runningOperation() else { return false }
    defer { operation.finish() }
    // It never starts an Experience and keeps nothing: with none on screen
    // that takes addresses, the link is the app's.
    guard let experience = ExperienceAddresses.onScreen else { return false }
    return experience.navigate(to: ExperienceAddresses.address(of: url))
  }

  // MARK: - Profile Management

  /// Change the locale and fetch that locale's profile at once. Events the
  /// app sends meanwhile wait for the new profile, then reach Journeys
  /// against it. Pass nil to follow the device locale.
  public func setLocaleIdentifier(_ localeIdentifier: String?) async throws {
    guard let operation = runningOperation() else { throw NuxieError.notConfigured }
    defer { operation.finish() }
    let core = operation.graph.core
    core.runtimeSettings.setLocaleIdentifier(localeIdentifier)
    let locale = core.runtimeSettings.localeIdentifier()
    let distinctId = core.identity.getDistinctId()
    // The whole change counts as one fetch, so the withdrawal below already
    // holds the customer's events; they replay against the new locale's
    // profile, or go through once the last fetch for them settles.
    await core.journeys?.profileRefetchWillBegin(distinctId: distinctId)
    // Invalidate before the replacing fetch so an in-flight fetch under the
    // old locale cannot commit in the settings-to-claim window.
    await core.profile.localeDidChange()
    // A newer locale or customer asks for its own profile.
    _ = await core.profile.refetchProfileUntilSettled(distinctId: distinctId) {
      core.identity.getDistinctId() == distinctId
        && core.runtimeSettings.localeIdentifier() == locale
    }
    await core.journeys?.profileRefetchDidSettle(distinctId: distinctId)
    await core.features.syncFeatureInfo()
  }

  /// Restore purchases using the configured native or external purchase owner.
  public func restorePurchases() async -> RestoreResult {
    guard let core else { return .failed(NuxieError.notConfigured) }
    do { return try await core.transactionService.restore() }
    catch { return .failed(error) }
  }

  /// Replace the purchase delegate used by future purchase and restore calls.
  public func setPurchaseDelegate(_ purchaseDelegate: NuxiePurchaseDelegate?) throws {
    guard let operation = runningOperation() else { throw NuxieError.notConfigured }
    defer { operation.finish() }
    let core = operation.graph.core
    core.runtimeSettings.setPurchaseDelegate(purchaseDelegate)
  }

  /// Change ownership of future observed StoreKit transaction finishing.
  public func setPurchaseHandlingMode(
    _ purchaseHandlingMode: NuxieConfiguration.PurchaseHandlingMode
  ) throws {
    guard let operation = runningOperation() else { throw NuxieError.notConfigured }
    defer { operation.finish() }
    let core = operation.graph.core
    core.runtimeSettings.setPurchaseHandlingMode(purchaseHandlingMode)
  }

  // MARK: - Internal Event Queue Controls

  /// Manually flush the network queue
  /// - Returns: True if flush was initiated
  @discardableResult
  internal func flushEvents() async -> Bool {
    guard let operation = runningOperation() else { return false }
    defer { operation.finish() }
    let eventLog = operation.graph.core.eventLog
    return await eventLog.flushEvents()
  }

  /// Get current network queue size
  /// - Returns: Number of events queued for network delivery
  internal func getQueuedEventCount() async -> Int {
    guard let operation = runningOperation() else { return 0 }
    defer { operation.finish() }
    let eventLog = operation.graph.core.eventLog
    return await eventLog.getQueuedEventCount()
  }

  /// Pause event queue (stops network delivery)
  internal func pauseEventQueue() async {
    guard let operation = runningOperation() else { return }
    defer { operation.finish() }
    let eventLog = operation.graph.core.eventLog
    await eventLog.pauseEventQueue()
  }

  /// Resume event queue (enables network delivery)
  internal func resumeEventQueue() async {
    guard let operation = runningOperation() else { return }
    defer { operation.finish() }
    let eventLog = operation.graph.core.eventLog
    await eventLog.resumeEventQueue()
  }

  // MARK: - Feature Access

  /// How a feature check resolves.
  public enum FeatureCheckPolicy: Sendable {
    /// Serve from cache when fresh; hit the server otherwise (default).
    case cacheFirst
    /// Always ask the server (authoritative; use for critical operations).
    case remote

    /// Canonical wrapper encoding pinned by
    /// `fixtures/encodings/feature-usage.json`.
    @_spi(Testing)
    public var wireValue: String {
      switch self {
      case .cacheFirst: "cacheFirst"
      case .remote: "remote"
      }
    }
  }

  /// Check whether the user has access to a feature.
  /// For metered features, checks the balance against `requiredBalance`.
  /// For instant cache-only reads (e.g. SwiftUI), use `features` instead.
  public func hasFeature(
    _ featureId: String,
    requiredBalance: Double = 1,
    entityId: String? = nil,
    policy: FeatureCheckPolicy = .cacheFirst
  ) async throws -> FeatureAccess {
    guard let operation = runningOperation() else {
      throw NuxieError.notConfigured
    }
    defer { operation.finish() }

    let featureService = operation.graph.core.features
    switch policy {
    case .cacheFirst:
      return try await featureService.checkWithCache(
        featureId: featureId,
        requiredBalance: requiredBalance,
        entityId: entityId,
        forceRefresh: false
      )
    case .remote:
      let result = try await featureService.check(
        featureId: featureId,
        requiredBalance: requiredBalance,
        entityId: entityId
      )
      return FeatureAccess(from: result)
    }
  }

  // MARK: - Feature Usage

  /// Report usage of a metered feature in the background.
  ///
  /// Feature usage is an authoritative command, so it is never sent through the background
  /// batch queue. Prefer `useFeatureAndWait` when the caller needs the confirmed result.
  ///
  /// This convenience method sends the confirmed usage request on a background task and logs
  /// failures. Local balance is reconciled only from the server response.
  ///
  /// - Parameters:
  ///   - featureId: The feature identifier (external ID configured in Nuxie dashboard)
  ///   - amount: The amount to consume (default: 1)
  ///   - entityId: Optional entity ID for entity-based limits (e.g., per-project usage)
  ///   - metadata: Optional additional metadata to record with the usage event
  ///
  /// - Example:
  /// ```swift
  /// // Consume 1 unit of "ai_generations" feature
  /// NuxieSDK.shared.useFeature("ai_generations")
  ///
  /// // Consume 5 credits for a premium export
  /// NuxieSDK.shared.useFeature("export_credits", amount: 5)
  ///
  /// // Track per-project usage
  /// NuxieSDK.shared.useFeature("api_calls", amount: 1, entityId: "project-123")
  /// ```
  public func useFeature(
    _ featureId: String,
    amount: Double = 1,
    entityId: String? = nil,
    metadata: [String: Any]? = nil
  ) {
    guard let operation = runningOperation() else {
      LogWarning("useFeature called before SDK setup")
      return
    }
    let run = operation.graph

    // Boxed: metadata is a write-once snapshot handed to the SDK.
    let metadataBox = UncheckedSendable(metadata)
    let launched = run.launchFacadeTask { [operation] in
      defer { operation.finish() }
      do {
        _ = try await self.useFeatureAndWait(
          featureId,
          amount: amount,
          entityId: entityId,
          metadata: metadataBox.value,
          run: run
        )
      } catch {
        LogWarning("useFeature failed: \(error)")
      }
    }
    if !launched {
      operation.finish()
    }
  }

  /// Report usage of a metered feature and wait for server confirmation.
  ///
  /// This method sends the usage directly to the server (blocking) and returns the result,
  /// including updated balance information. Use this when you need confirmation that the
  /// usage was recorded, such as for critical or irreversible operations.
  /// When one unsynchronized native App Store purchase matches the Feature, the SDK
  /// verifies that purchase and consumes this usage atomically. The returned
  /// `authoritativeAccess` then contains the resulting server-authoritative balance.
  ///
  /// - Parameters:
  ///   - featureId: The feature identifier (external ID configured in Nuxie dashboard)
  ///   - amount: The amount to consume (default: 1)
  ///   - entityId: Optional entity ID for entity-based limits (e.g., per-project usage)
  ///   - setUsage: If true, reports cumulative usage and charges only the increase; lower totals never restore credits (default: false)
  ///   - metadata: Optional additional metadata to record with the usage event
  /// - Returns: FeatureUsageResult with usage confirmation and updated balance
  /// - Throws: `CancellationError` if the active identity changes before the
  ///   usage command is durably admitted, or `NuxieError` if the SDK is not
  ///   configured or the request fails.
  ///
  /// - Example:
  /// ```swift
  /// // Consume and confirm usage
  /// let result = try await NuxieSDK.shared.useFeatureAndWait("ai_generations")
  /// if result.success {
  ///     let remaining = result.authoritativeAccess?.balance
  ///         ?? result.usage?.remaining
  ///     print("Remaining: \(remaining ?? 0)")
  /// }
  /// ```
  @discardableResult
  public func useFeatureAndWait(
    _ featureId: String,
    amount: Double = 1,
    entityId: String? = nil,
    setUsage: Bool = false,
    metadata: [String: Any]? = nil
  ) async throws -> FeatureUsageResult {
    guard let operation = runningOperation() else {
      throw NuxieError.notConfigured
    }
    defer { operation.finish() }

    return try await useFeatureAndWait(
      featureId,
      amount: amount,
      entityId: entityId,
      setUsage: setUsage,
      metadata: metadata,
      run: operation.graph
    )
  }

  private func useFeatureAndWait(
    _ featureId: String,
    amount: Double,
    entityId: String?,
    setUsage: Bool = false,
    metadata: [String: Any]?,
    run: NuxieSDKRun
  ) async throws -> FeatureUsageResult {
    guard amount.isFinite, amount > 0, amount.rounded() == amount, amount <= 9_007_199_254_740_991 else {
      throw StoreKitError.apiMisuse(reason: "Feature quantity must be a positive exact integer")
    }
    let core = run.core

    let identityService = core.identity
    let distinctId = identityService.getDistinctId()

    if !setUsage,
       let purchaseBackedResult = try await core.transactionObserver
        .useFeatureWithPendingPurchase(
          distinctId: distinctId,
          featureId: featureId,
          amount: amount,
          entityId: entityId,
          metadata: metadata?.mapValues(AnyCodable.init)
        ) {
      if purchaseBackedResult.success {
        await captureAcceptedFeatureUse(
          featureId: featureId,
          amount: amount,
          entityId: entityId,
          metadata: metadata,
          eventId: purchaseBackedResult.consumptionReceipt?.historyEventId(scope: ProfileStorageScope(
            apiKey: core.configuration.apiKey, environment: core.configuration.environment
          ).cacheSubdirectory),
          distinctId: distinctId,
          eventLog: core.eventLog,
          timestamp: purchaseBackedResult.consumptionReceipt?.occurredAt
        )
      }
      return purchaseBackedResult
    }

    guard identityService.getDistinctId() == distinctId else {
      throw CancellationError()
    }

    let metadataBox = UncheckedSendable(metadata)
    return try await core.featureUseCommands.use(
      distinctId: distinctId,
      featureId: featureId,
      amount: amount,
      entityId: entityId,
      setUsage: setUsage,
      metadata: metadataBox.value
    )
  }

  /// Consume an exact quantity using an operation ID retained by the caller across retries.
  public func consumeFeature(
    _ featureId: String,
    quantity: Double = 1,
    operationId: String,
    entityId: String? = nil
  ) async throws -> FeatureConsumptionResult {
    guard let operation = runningOperation() else { throw NuxieError.notConfigured }
    defer { operation.finish() }
    let core = operation.graph.core
    let result = try await core.featureUseCommands.use(
      distinctId: core.identity.getDistinctId(), featureId: featureId, amount: quantity,
      entityId: entityId, setUsage: false, metadata: nil, operationId: operationId
    )
    guard let receipt = result.consumptionReceipt else { throw NuxieNetworkError.invalidResponse }
    return FeatureConsumptionResult(receipt)
  }

  /// Runs the identity mutation and its synchronous publication on MainActor.
  /// The caller owns publication ordering; projection switching must be its
  /// final step because it can synchronously reenter identify/reset.
  private final class IdentityPublicationAdmission: @unchecked Sendable {
    // Written by the synchronous MainActor publication and read only after the
    // same-thread call or DispatchQueue.main.sync returns.
    var shouldLaunchTransitionDrain = false
  }

  /// Tell the Nux runner, if one is set, who is on the device: `person`,
  /// read on the main actor where identity changes, either in a change's
  /// publication, which runs under the publication lock before anything
  /// can change identity again, or at setup.
  @MainActor
  private static func tellNux(_ core: NuxieCore, whoIsHere person: UInt64?) {
    guard let runner = core.configuration.nuxExperiences, let person else { return }
    runner.personIs(person)
  }

  private func mutateIdentityPublishing(
    _ identityService: IdentityServiceProtocol,
    _ mutation: IdentityMutation,
    publication: UncheckedSendable<@MainActor (IdentityTransition) -> Void>
  ) -> IdentityTransition? {
    if Thread.isMainThread {
      return MainActor.assumeIsolated {
        identityService.mutateIdentity(mutation, publishing: publication.value)
      }
    } else {
      return DispatchQueue.main.sync {
        MainActor.assumeIsolated {
          identityService.mutateIdentity(mutation, publishing: publication.value)
        }
      }
    }
  }

  private func captureAcceptedFeatureUse(
    featureId: String,
    amount: Double,
    entityId: String?,
    metadata: [String: Any]?,
    eventId: String?,
    distinctId: String,
    eventLog: EventLogProtocol,
    timestamp: Date? = nil
  ) async {
    var captureProperties: [String: Any] = [
      "feature_id": featureId,
      "amount": amount,
    ]
    if let entityId { captureProperties["entity_id"] = entityId }
    if let metadata { captureProperties["metadata"] = metadata }
    let capturePropertiesBox = UncheckedSendable(captureProperties)
    let enriched = await eventLog.prepareEventProperties(capturePropertiesBox.value)
    let exactEvent = NuxieEvent(
      id: eventId ?? UUID.v7().uuidString,
      name: SystemEventNames.featureUsed,
      distinctId: distinctId,
      properties: enriched,
      timestamp: timestamp ?? Date()
    )
    if let prepared = await eventLog.applyBeforeSend(to: exactEvent) {
      await eventLog.storePreparedEventInHistory(prepared)
    }
  }

}
