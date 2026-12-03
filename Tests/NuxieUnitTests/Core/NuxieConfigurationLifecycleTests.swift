import XCTest
@_spi(Testing) @_spi(Companion) @testable import Nuxie
@testable import NuxieTestSupport

private actor StartupLifecycleProbe {
    private let failRefetchAfterRelease: Bool
    private var refetchStarted = false
    private var refetchWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var recoveryCalls = 0
    private var featureSyncCalls = 0
    private var observerStopped = false

    init(failRefetchAfterRelease: Bool = false) {
        self.failRefetchAfterRelease = failRefetchAfterRelease
    }

    func refetch() async throws {
        refetchStarted = true
        let waiters = refetchWaiters
        refetchWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuations.append($0) }
        if failRefetchAfterRelease {
            throw NuxieNetworkError.invalidResponse
        }
    }

    func waitForRefetch() async {
        guard !refetchStarted else { return }
        await withCheckedContinuation { refetchWaiters.append($0) }
    }

    func releaseRefetch() {
        let continuations = releaseContinuations
        releaseContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    func recordRecovery() { recoveryCalls += 1 }
    func recordFeatureSync() { featureSyncCalls += 1 }
    func recordObserverStopped() { observerStopped = true }

    func snapshot() -> (recovery: Int, featureSync: Int, stopped: Bool) {
        (recoveryCalls, featureSyncCalls, observerStopped)
    }
}

private actor SuspendingTransactionObserver: TransactionObserverProtocol {
    private var usageStarted = false
    private var listeningStopped = false
    private var usageStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var usageReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var listeningStoppedWaiters: [CheckedContinuation<Void, Never>] = []

    func startListening() {}
    func stopListening() async {
        listeningStopped = true
        let waiters = listeningStoppedWaiters
        listeningStoppedWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func syncTransaction(
        transactionJws: String,
        transactionId: String,
        productId: String?,
        originalTransactionId: String?
    ) async -> Bool {
        false
    }

    func syncCurrentEntitlements(
        distinctId: String,
        purpose: CurrentEntitlementSyncPurpose
    ) async -> CurrentEntitlementSyncResult {
        CurrentEntitlementSyncResult()
    }

    func purchaseCompletionEventId(transactionId: String) async -> String {
        "purchase-completed:lifecycle:\(transactionId)"
    }

    func useFeatureWithPendingPurchase(
        distinctId: String,
        featureId: String,
        amount: Double,
        entityId: String?,
        metadata: [String: AnyCodable]?
    ) async throws -> FeatureUsageResult? {
        usageStarted = true
        let waiters = usageStartedWaiters
        usageStartedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { usageReleaseWaiters.append($0) }
        return nil
    }

    func waitUntilUsageStarts() async {
        guard !usageStarted else { return }
        await withCheckedContinuation { usageStartedWaiters.append($0) }
    }

    func releaseUsage() {
        let waiters = usageReleaseWaiters
        usageReleaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilListeningStops() async {
        guard !listeningStopped else { return }
        await withCheckedContinuation { listeningStoppedWaiters.append($0) }
    }
}

private actor ShutdownCompletionProbe {
    private var completed = false

    func recordCompletion() {
        completed = true
    }

    func isComplete() -> Bool {
        completed
    }
}

private final class LifecycleCancellationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !isSignalled else { return [] }
            isSignalled = true
            let waiters = self.waiters
            self.waiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadySignalled = lock.withLock { () -> Bool in
                guard !isSignalled else { return true }
                waiters.append(continuation)
                return false
            }
            if alreadySignalled {
                continuation.resume()
            }
        }
    }
}

private actor LifecycleTransitionGate {
    nonisolated let cancellation = LifecycleCancellationSignal()
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func suspendUntilReleased() async {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { releaseWaiters.append($0) }
        } onCancel: {
            cancellation.signal()
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor ForegroundPresentationAdmissionProbe {
    private let presenter: any JourneyPresenting
    private var observedOpenAdmission: Bool?
    private var observationWaiters: [CheckedContinuation<Bool, Never>] = []

    init(presenter: any JourneyPresenting) {
        self.presenter = presenter
    }

    func initialize() async {}
    func handleEvent(_ event: NuxieEvent) async { _ = event }
    func handleEvent(
        _ event: NuxieEvent,
        admittedProfileGeneration: UInt64?
    ) async -> Bool {
        _ = event
        _ = admittedProfileGeneration
        return true
    }
    nonisolated func eventAdmissionGeneration() -> UInt64 { 0 }
    func onAppDidEnterBackground() async {}
    func onAppWillEnterForeground() async {}

    func onAppBecameActive() async {
        let reservation = await presenter.reserveJourneyPresentation(
            ownerDistinctId: "lifecycle-customer"
        )
        let observedOpenAdmission = reservation != nil
        await reservation?.release()
        self.observedOpenAdmission = observedOpenAdmission
        let waiters = observationWaiters
        observationWaiters.removeAll()
        waiters.forEach { $0.resume(returning: observedOpenAdmission) }
    }

    func handleUserChange(
        from oldDistinctId: String,
        to newDistinctId: String
    ) async {
        _ = oldDistinctId
        _ = newDistinctId
    }

    func profileDidCommit(
        _ snapshot: JourneyProfileCatalog.Snapshot,
        artifacts: PreparedJourneyArtifacts?,
        authority: ProfileDeliveryAuthority,
        admissionGeneration: UInt64,
        distinctId: String
    ) async {
        _ = snapshot
        _ = artifacts
        _ = authority
        _ = admissionGeneration
        _ = distinctId
    }

    func profileDidWithdraw(
        authority: ProfileDeliveryAuthority?,
        admissionGeneration: UInt64,
        distinctId: String
    ) async {
        _ = authority
        _ = admissionGeneration
        _ = distinctId
    }
    func profileDidClear(
        distinctId: String,
        admissionGeneration: UInt64
    ) async {
        _ = distinctId
        _ = admissionGeneration
    }
    func profileDidClearAll(admissionGeneration: UInt64) async {
        _ = admissionGeneration
    }

    func waitForObservation() async -> Bool {
        if let observedOpenAdmission { return observedOpenAdmission }
        return await withCheckedContinuation { continuation in
            observationWaiters.append(continuation)
        }
    }
}

extension ForegroundPresentationAdmissionProbe: JourneyServiceProtocol {}

/// Records the profile refetch bracket around a locale change, with the
/// profile fetches made by each step.
private actor LocaleRefetchRecorder: JourneyServiceProtocol {
    private let api: MockNuxieApi
    private(set) var steps: [String] = []

    init(api: MockNuxieApi) {
        self.api = api
    }

    private func record(_ step: String) async {
        let fetches = await api.fetchProfileCallCount
        let locale = await api.lastProfileLocale ?? "none"
        steps.append("\(step) after \(fetches) fetches, last \(locale)")
    }

    func profileRefetchWillBegin(distinctId: String) async {
        await record("refetch-begin")
    }

    func profileRefetchDidSettle(distinctId: String) async {
        await record("refetch-settle")
    }

    func profileDidWithdraw(
        authority: ProfileDeliveryAuthority?,
        admissionGeneration: UInt64,
        distinctId: String
    ) async {
        await record("withdraw")
    }

    func initialize() async {}
    func handleEvent(_ event: NuxieEvent) async {}
    func handleEvent(_ event: NuxieEvent, admittedProfileGeneration: UInt64?) async -> Bool { true }
    nonisolated func eventAdmissionGeneration() -> UInt64 { 0 }
    func onAppDidEnterBackground() async {}
    func onAppWillEnterForeground() async {}
    func onAppBecameActive() async {}
    func handleUserChange(from oldDistinctId: String, to newDistinctId: String) async {}
    func profileDidCommit(
        _ snapshot: JourneyProfileCatalog.Snapshot,
        artifacts: PreparedJourneyArtifacts?,
        authority: ProfileDeliveryAuthority,
        admissionGeneration: UInt64,
        distinctId: String
    ) async {}
    func profileDidClear(distinctId: String, admissionGeneration: UInt64) async {}
    func profileDidClearAll(admissionGeneration: UInt64) async {}
}

/// Background preparation in the lifecycle tests never reaches a release.
private struct UnusedJourneyReleaseAcquirer: JourneyReleaseAcquiring {
    struct Unused: Error {}

    func prepareJourneyArtifacts(
        for snapshot: JourneyProfileCatalog.Snapshot
    ) async throws -> JourneyProfileArtifactPreparation {
        throw Unused()
    }

    func prepareRuntimeRelease(
        release: AuthenticatedJourneyRelease,
        delivery: JourneyReleaseDelivery,
        intent: JourneyReleasePreparationIntent,
        pinnedArtifacts: JourneyPinnedReleaseArtifacts?
    ) async throws -> PreparedRuntimeRelease? {
        throw Unused()
    }

    func preparePresentation(
        release: AuthenticatedJourneyRelease,
        delivery: JourneyReleaseDelivery,
        pinnedArtifacts: JourneyPinnedReleaseArtifacts?,
        preparedReleases: JourneyPreparedReleaseStore?,
        productResolver: @escaping @Sendable (String) async throws -> [StoreProduct]
    ) async throws -> PreparedJourneyPresentation {
        throw Unused()
    }
}

private final class LifecycleOrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func append(_ entry: String) { lock.withLock { recorded.append(entry) } }
    var entries: [String] { lock.withLock { recorded } }
}

final class NuxieConfigurationLifecycleTests: XCTestCase {
    func testForegroundPresentationAuthorityOpensBeforeRuntimesResume() async {
        await NuxieSDK.shared.shutdown()

        let identity = MockIdentityService()
        identity.setDistinctId("lifecycle-customer")
        let profile = MockProfileService()
        let experiences = MockExperienceService()
        let eventLog = MockEventLog()
        eventLog.identity = identity
        let dateProvider = MockDateProvider()
        let windowProvider = MockWindowProvider()
        let presenter = await MainActor.run {
            ExperiencePresentationService(
                windowProvider: windowProvider,
                experiences: experiences,
                eventLog: eventLog,
                identity: identity
            )
        }
        let journeys = ForegroundPresentationAdmissionProbe(
            presenter: presenter
        )
        let features = FeatureService(
            api: MockNuxieApi(),
            identity: identity,
            profile: profile,
            dateProvider: dateProvider,
            featureInfo: FeatureInfo(),
            cacheTTL: 60
        )
        let suiteName = "com.nuxie.test.lifecycle-order.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        let lifecycle = NuxieLifecycleCoordinator(
            lifecycleTracker: AppLifecycleTracker(
                userDefaults: userDefaults,
                eventSink: DiscardingSystemEventSink()
            ),
            journeys: journeys,
            eventLog: eventLog,
            profile: profile,
            experiences: experiences,
            experiencePresentation: presenter,
            journeyPresentation: presenter,
            features: features
        )
        lifecycle.start()

        await MainActor.run {
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidBecomeActive,
                object: nil
            )
        }
        let observedOpenAdmission = await journeys.waitForObservation()

        await lifecycle.stop()
        userDefaults.removePersistentDomain(forName: suiteName)
        XCTAssertTrue(
            observedOpenAdmission,
            "foreground runtime resume must not wait on its own lifecycle worker"
        )
    }

    /// Backgrounding, memory warnings, and becoming active all reach
    /// background preparation synchronously on the main queue, outside the
    /// FIFO worker, so none of them waits behind a slow profile refetch.
    func testLifecycleFansOutPreparationPauseResumeAndMemoryWarning() async {
        await NuxieSDK.shared.shutdown()

        let log = LifecycleOrderLog()
        let identity = MockIdentityService()
        identity.setDistinctId("lifecycle-customer")
        let profile = MockProfileService()
        let experiences = MockExperienceService()
        experiences.preparationCallObserver = { call in
            switch call {
            case .enterBackground: log.append("experiences.onAppDidEnterBackground")
            case .memoryWarning: log.append("experiences.didReceiveMemoryWarning")
            case .becameActive: log.append("experiences.onAppBecameActive")
            default: break
            }
        }
        let eventLog = MockEventLog()
        eventLog.identity = identity
        let presenter = await MainActor.run {
            ExperiencePresentationService(
                windowProvider: MockWindowProvider(),
                experiences: experiences,
                eventLog: eventLog,
                identity: identity
            )
        }
        let features = FeatureService(
            api: MockNuxieApi(),
            identity: identity,
            profile: profile,
            dateProvider: MockDateProvider(),
            featureInfo: FeatureInfo(),
            cacheTTL: 60
        )
        let suiteName = "com.nuxie.test.lifecycle-preparation.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        let lifecycle = NuxieLifecycleCoordinator(
            lifecycleTracker: AppLifecycleTracker(
                userDefaults: userDefaults,
                eventSink: DiscardingSystemEventSink()
            ),
            journeys: ForegroundPresentationAdmissionProbe(presenter: presenter),
            eventLog: eventLog,
            profile: profile,
            experiences: experiences,
            experiencePresentation: presenter,
            journeyPresentation: presenter,
            features: features
        )
        lifecycle.start()
        // Let start()'s initial-state check on the main queue settle.
        await MainActor.run {}

        let pausedSynchronously = await MainActor.run { () -> Bool in
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidEnterBackground,
                object: nil
            )
            return log.entries.contains("experiences.onAppDidEnterBackground")
        }
        XCTAssertTrue(pausedSynchronously, "the pause must not wait for the lifecycle worker")

        #if canImport(UIKit)
        let memoryWarning = NuxieSystemNotifications.appDidReceiveMemoryWarning
        XCTAssertNotNil(memoryWarning)
        if let memoryWarning {
            let notedSynchronously = await MainActor.run { () -> Bool in
                NotificationCenter.default.post(name: memoryWarning, object: nil)
                return log.entries.contains("experiences.didReceiveMemoryWarning")
            }
            XCTAssertTrue(notedSynchronously)
        }
        #else
        XCTAssertNil(NuxieSystemNotifications.appDidReceiveMemoryWarning)
        #endif

        let resumedSynchronously = await MainActor.run { () -> Bool in
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidBecomeActive,
                object: nil
            )
            return log.entries.contains("experiences.onAppBecameActive")
        }
        XCTAssertTrue(resumedSynchronously, "the resume must not wait for the lifecycle worker")

        await lifecycle.stop()
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    /// The Nux runner hears where the person is from the lifecycle, on the
    /// main queue as UIKit posts it and outside the FIFO worker, so it can
    /// begin a background task before the app is suspended: away as the app
    /// enters the background, back as it is about to enter the foreground,
    /// and nothing as it becomes active. Oracle: the map's ruling that
    /// presence moves from the presenter into the host, fed by the
    /// lifecycle coordinator, and the presenter's rule it replaces (away on
    /// entering the background, back on the way to the foreground,
    /// resigning active is not leaving).
    func testTheNuxRunnerHearsWhereThePersonIsFromTheLifecycle() async {
        await NuxieSDK.shared.shutdown()

        let identity = MockIdentityService()
        let profile = MockProfileService()
        let experiences = MockExperienceService()
        let eventLog = MockEventLog()
        eventLog.identity = identity
        let presenter = await MainActor.run {
            ExperiencePresentationService(
                windowProvider: MockWindowProvider(),
                experiences: experiences,
                eventLog: eventLog,
                identity: identity
            )
        }
        let features = FeatureService(
            api: MockNuxieApi(),
            identity: identity,
            profile: profile,
            dateProvider: MockDateProvider(),
            featureInfo: FeatureInfo(),
            cacheTTL: 60
        )
        let runner = await MainActor.run { PresenceHearingRunner() }
        let suiteName = "com.nuxie.test.lifecycle-nux.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        let lifecycle = NuxieLifecycleCoordinator(
            lifecycleTracker: AppLifecycleTracker(
                userDefaults: userDefaults,
                eventSink: DiscardingSystemEventSink()
            ),
            journeys: ForegroundPresentationAdmissionProbe(presenter: presenter),
            eventLog: eventLog,
            profile: profile,
            experiences: experiences,
            experiencePresentation: presenter,
            journeyPresentation: presenter,
            features: features,
            nux: runner
        )
        lifecycle.start()
        await MainActor.run {}

        let heard = await MainActor.run { () -> [[Bool]] in
            let center = NotificationCenter.default
            center.post(name: NuxieSystemNotifications.appDidEnterBackground, object: nil)
            let away = runner.heard
            center.post(name: NuxieSystemNotifications.appWillEnterForeground, object: nil)
            let back = runner.heard
            center.post(name: NuxieSystemNotifications.appDidBecomeActive, object: nil)
            return [away, back, runner.heard]
        }
        XCTAssertEqual(heard[0], [false], "away did not reach the runner as the app entered the background")
        XCTAssertEqual(heard[1], [false, true], "back did not reach the runner on the way to the foreground")
        XCTAssertEqual(heard[2], [false, true], "becoming active told the runner something")

        await lifecycle.stop()
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    /// A resume can never undo a later pause. Backgrounding while an
    /// activation's profile refetch is still running leaves preparation
    /// paused once that refetch returns. A pause from before the activation,
    /// such as a launch that read as background, lifts at the activation
    /// itself rather than after the refetch.
    func testActivationResumeCannotUndoALaterPause() async {
        await NuxieSDK.shared.shutdown()

        let refetch = LifecycleTransitionGate()
        let identity = MockIdentityService()
        identity.setDistinctId("lifecycle-customer")
        let profile = MockProfileService()
        profile.setOnAppBecameActive { await refetch.suspendUntilReleased() }
        let experiences = ExperienceService(
            productService: ProductService(),
            eventLog: MockEventLog(),
            transactionServiceProvider: {
                fatalError("the lifecycle needs no transaction service")
            },
            systemEventSink: DiscardingSystemEventSink(),
            releaseStore: UnusedJourneyReleaseAcquirer(),
            automaticPreparation: true
        )
        let preparation = experiences.preparedReleaseStore.gate
        let eventLog = MockEventLog()
        eventLog.identity = identity
        let presenter = await MainActor.run {
            ExperiencePresentationService(
                windowProvider: MockWindowProvider(),
                experiences: MockExperienceService(),
                eventLog: eventLog,
                identity: identity
            )
        }
        let journeys = ForegroundPresentationAdmissionProbe(presenter: presenter)
        let features = FeatureService(
            api: MockNuxieApi(),
            identity: identity,
            profile: profile,
            dateProvider: MockDateProvider(),
            featureInfo: FeatureInfo(),
            cacheTTL: 60
        )
        let suiteName = "com.nuxie.test.lifecycle-resume-order.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        let lifecycle = NuxieLifecycleCoordinator(
            lifecycleTracker: AppLifecycleTracker(
                userDefaults: userDefaults,
                eventSink: DiscardingSystemEventSink()
            ),
            journeys: journeys,
            eventLog: eventLog,
            profile: profile,
            experiences: experiences,
            experiencePresentation: presenter,
            journeyPresentation: presenter,
            features: features
        )
        lifecycle.start()
        await MainActor.run {}

        await MainActor.run {
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidEnterBackground,
                object: nil
            )
        }
        XCTAssertTrue(preparation.snapshot().isBackgrounded)

        let resumedAtActivation = await MainActor.run { () -> Bool in
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidBecomeActive,
                object: nil
            )
            return !preparation.snapshot().isBackgrounded
        }
        XCTAssertTrue(resumedAtActivation, "an activation must lift the pause without the profile refetch")
        await refetch.waitUntilStarted()

        await MainActor.run {
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidEnterBackground,
                object: nil
            )
        }
        await refetch.release()
        // The worker finishes that activation with the Journey runtime.
        _ = await journeys.waitForObservation()
        await lifecycle.stop()
        userDefaults.removePersistentDomain(forName: suiteName)
        await experiences.shutdownPreparation()

        XCTAssertTrue(
            preparation.snapshot().isBackgrounded,
            "the activation's late resume undid the pause that followed it"
        )
    }

    func testSetupRejectsInvalidDeliveryCounts() async {
        await assertSetupRejects(
            { $0.testingOverrides.eventBatchSize = 0 },
            reason: "eventBatchSize must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushAt = 0 },
            reason: "flushAt must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            { $0.testingOverrides.maxQueueSize = -1 },
            reason: "maxQueueSize must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            {
                $0.testingOverrides.flushAt = 11
                $0.testingOverrides.maxQueueSize = 10
            },
            reason: "flushAt must not exceed maxQueueSize"
        )

        let unsupportedCount = Int(Int32.max) + 1
        await assertSetupRejects(
            { $0.testingOverrides.eventBatchSize = unsupportedCount },
            reason: "eventBatchSize must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            {
                $0.testingOverrides.flushAt = unsupportedCount
                $0.testingOverrides.maxQueueSize = unsupportedCount
            },
            reason: "flushAt must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            { $0.testingOverrides.maxQueueSize = unsupportedCount },
            reason: "maxQueueSize must be between 1 and \(Int32.max)"
        )
        await assertSetupRejects(
            { $0.testingOverrides.maxQueueSize = Int.max },
            reason: "maxQueueSize must be between 1 and \(Int32.max)"
        )
    }

    func testValidatorAcceptsMaximumSupportedDeliveryCounts() throws {
        let configuration = NuxieConfiguration(apiKey: "configuration-key")
        let maximumCount = Int(Int32.max)
        configuration.testingOverrides.eventBatchSize = maximumCount
        configuration.testingOverrides.flushAt = maximumCount
        configuration.testingOverrides.maxQueueSize = maximumCount

        XCTAssertNoThrow(try NuxieConfigurationValidator.validate(
            NuxieInternalConfiguration(testingOverrides: configuration.testingOverrides)
        ))
    }

    func testValidatorRejectsDeliveryCountAboveSupportedMaximum() throws {
        let configuration = NuxieConfiguration(apiKey: "configuration-key")
        configuration.testingOverrides.eventBatchSize = Int(Int32.max) + 1

        XCTAssertThrowsError(try NuxieConfigurationValidator.validate(
            NuxieInternalConfiguration(testingOverrides: configuration.testingOverrides)
        ))
    }

    func testSetupRejectsInvalidRetryConfiguration() async {
        await assertSetupRejects(
            { $0.testingOverrides.retryCount = -1 },
            reason: "retryCount must be nonnegative"
        )
        await assertSetupRejects(
            { $0.testingOverrides.retryDelay = .nan },
            reason: "retryDelay must be finite and nonnegative"
        )
        await assertSetupRejects(
            { $0.testingOverrides.retryDelay = -.infinity },
            reason: "retryDelay must be finite and nonnegative"
        )
        await assertSetupRejects(
            {
                $0.testingOverrides.retryCount = 1_025
                $0.testingOverrides.retryDelay = 1
            },
            reason: "retryCount and retryDelay produce an unschedulable backoff"
        )
    }

    func testSetupRejectsInvalidTimerAndCacheIntervals() async {
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = 0 },
            reason: "flushInterval must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = -1 },
            reason: "flushInterval must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = .nan },
            reason: "flushInterval must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = .infinity },
            reason: "flushInterval must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = TimeInterval(UInt64.max) / 1_000_000_000 },
            reason: "flushInterval is too large to schedule safely"
        )
        await assertSetupRejects(
            { $0.testingOverrides.flushInterval = .leastNonzeroMagnitude },
            reason: "flushInterval is too small to schedule safely"
        )
        await assertSetupRejects(
            { $0.testingOverrides.featureCacheTTL = 0 },
            reason: "featureCacheTTL must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.featureCacheTTL = -1 },
            reason: "featureCacheTTL must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.featureCacheTTL = .nan },
            reason: "featureCacheTTL must be finite and greater than zero"
        )
        await assertSetupRejects(
            { $0.testingOverrides.featureCacheTTL = .infinity },
            reason: "featureCacheTTL must be finite and greater than zero"
        )
    }

    func testValidatorAcceptsOneNanosecondFlushIntervalBoundary() throws {
        let configuration = NuxieConfiguration(apiKey: "configuration-key")
        configuration.testingOverrides.flushInterval = 1 / 1_000_000_000

        XCTAssertNoThrow(try NuxieConfigurationValidator.validate(
            NuxieInternalConfiguration(testingOverrides: configuration.testingOverrides)
        ))
    }

    func testWarmJourneyRecoveryDoesNotWaitForItsOwnEventLogStartup() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mocks = MockFactory.shared
        await mocks.resetAll()
        let identity = MockIdentityService()
        identity.setDistinctId("returning-customer")
        let log = EventLog(
            identity: identity,
            dateProvider: MockDateProvider(),
            apiClient: MockNuxieApi(),
            store: SQLiteEventStore()
        )
        // A cached authenticated profile establishes this scope before SDK
        // startup. Keep the real journal and EventLog readiness gate.
        let journeys = JourneyService(
            identity: identity, events: log,
            dateProvider: MockDateProvider(), sleepProvider: MockSleepProvider(),
            journalDirectory: directory.appendingPathComponent("journeys"),
            storageScope: .testFixture, featureAccess: { _ in nil },
            dispatcher: JourneyEffectDispatcher(identity: identity, events: log),
            pinnedReleaseAuthenticator: { _, _ in throw JourneyJournalError.invalidState },
            timezones: try XCTUnwrap(SignedTimezoneBundle.installed)
        )
        var overrides = mocks.unitTestOverrides()
        overrides.identity = identity
        overrides.eventLog = log
        overrides.journeys = journeys
        let configuration = NuxieConfiguration(apiKey: "warm-start-test")
        configuration.testingOverrides.customStoragePath = directory
        configuration.testingOverrides.suppressBackgroundWork = true
        try sdk.setup(with: configuration, overrides: overrides)
        let completed = expectation(description: "warm startup completes")
        let startup = Task {
            await sdk.waitForStartupTasks()
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        // Unwedge RED so the suite reports failure instead of hanging.
        try await log.configure(configuration: configuration)
        await startup.value
        await sdk.shutdown()
    }

    func testSetupAcceptsZeroRetryDelayAndExistingDefaults() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()

        let configuration = NuxieConfiguration(apiKey: "configuration-key")
        configuration.testingOverrides.retryDelay = 0
        configuration.testingOverrides.suppressBackgroundWork = true

        try sdk.setup(with: configuration)
        XCTAssertTrue(sdk.isSetup)
        await sdk.shutdown()
    }

    func testBackgroundWorkSuppressionRequiresAnExplicitTestingOverride() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()

        let observer = MockTransactionObserver()
        var overrides = mocks.unitTestOverrides()
        overrides.transactionObserver = observer
        let configuration = NuxieConfiguration(apiKey: "explicit-background-work-control")
        configuration.testingOverrides.suppressBackgroundWork = true

        try sdk.setup(with: configuration, overrides: overrides)
        await sdk.waitForStartupTasks()

        XCTAssertEqual(mocks.profileService.fetchCallCount, 0)
        let observerStarted = await observer.startListeningCalled
        XCTAssertFalse(observerStarted)
        await sdk.shutdown()
    }

    func testBackgroundWorkRunsByDefaultWhenXCTestIsAttached() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()

        let observer = MockTransactionObserver()
        var overrides = mocks.unitTestOverrides()
        overrides.transactionObserver = observer

        try sdk.setup(
            with: NuxieConfiguration(apiKey: "xctest-does-not-change-production-behavior"),
            overrides: overrides
        )
        await sdk.waitForStartupTasks()

        XCTAssertEqual(mocks.profileService.fetchCallCount, 1)
        let observerStarted = await observer.startListeningCalled
        XCTAssertTrue(observerStarted)
        await sdk.shutdown()
    }

    func testShutdownCompletesForTheDefaultTestGraph() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()
        try sdk.setup(
            with: configurationWithoutBackgroundWork(apiKey: "shutdown-lifecycle-key"),
            overrides: mocks.unitTestOverrides()
        )

        await sdk.shutdown()

        XCTAssertFalse(sdk.isSetup)
        XCTAssertNil(sdk.core)
    }

    func testConcurrentFacadeLifecycleStressLeavesNoRunningGraphOrPresentation() async {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()
        let overrides = UncheckedSendable(mocks.unitTestOverrides())

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<80 {
                switch index % 4 {
                case 0:
                    group.addTask {
                        let configuration = NuxieConfiguration(
                            apiKey: "concurrent-lifecycle-\(index)"
                        )
                        configuration.testingOverrides.suppressBackgroundWork = true
                        try? sdk.setup(
                            with: configuration,
                            overrides: overrides.value
                        )
                    }
                case 1:
                    group.addTask {
                        sdk.trigger("concurrent-lifecycle-trigger")
                    }
                case 2:
                    group.addTask {
                        sdk.identify("concurrent-user-\(index)")
                    }
                default:
                    group.addTask {
                        await sdk.shutdown()
                    }
                }
            }
        }

        await sdk.shutdown()
        sdk.trigger("post-shutdown-trigger")
        sdk.identify("post-shutdown-user")
        await Task.yield()

        XCTAssertFalse(sdk.isSetup)
        XCTAssertNil(sdk.core)
        let isPresented = await mocks.experiencePresentationService.isExperiencePresented
        XCTAssertFalse(isPresented)
    }

    func testShutdownWaitsForSuspendedPublicOperationBeforeReplacementSetup() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()

        let mocks = MockFactory.shared
        await mocks.resetAll()
        let firstAPI = MockNuxieApi()
        let firstObserver = SuspendingTransactionObserver()
        var firstOverrides = mocks.unitTestOverrides()
        firstOverrides.api = firstAPI
        firstOverrides.transactionObserver = firstObserver

        try sdk.setup(
            with: configurationWithoutBackgroundWork(apiKey: "first-lifecycle-key"),
            overrides: firstOverrides
        )

        let usage = Task {
            try await sdk.useFeatureAndWait("generation-bound-feature")
        }
        await firstObserver.waitUntilUsageStarts()

        let shutdownCompletion = ShutdownCompletionProbe()
        let shutdown = Task {
            await sdk.shutdown()
            await shutdownCompletion.recordCompletion()
        }
        await firstObserver.waitUntilListeningStops()

        XCTAssertFalse(sdk.isSetup)
        XCTAssertNil(sdk.core)
        let shutdownFinishedWhileUsageWasSuspended = await shutdownCompletion.isComplete()
        XCTAssertFalse(shutdownFinishedWhileUsageWasSuspended)

        await firstObserver.releaseUsage()
        let result = try await usage.value
        await shutdown.value

        XCTAssertTrue(result.success)
        let firstAPICalls = await firstAPI.trackEventCallCount
        XCTAssertEqual(firstAPICalls, 1)

        let secondAPI = MockNuxieApi()
        var secondOverrides = mocks.unitTestOverrides()
        secondOverrides.api = secondAPI
        secondOverrides.transactionObserver = MockTransactionObserver()
        try sdk.setup(
            with: configurationWithoutBackgroundWork(apiKey: "second-lifecycle-key"),
            overrides: secondOverrides
        )
        let replacementCore = try XCTUnwrap(sdk.core)
        XCTAssertTrue(sdk.core === replacementCore)
        let secondAPICalls = await secondAPI.trackEventCallCount
        XCTAssertEqual(secondAPICalls, 0)

        await sdk.shutdown()
    }

    func testShutdownStopsLifecycleIntakeAndJoinsActiveTransitionBeforeTeardown() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()

        let mocks = MockFactory.shared
        await mocks.resetAll()
        let gate = LifecycleTransitionGate()
        let profile = MockProfileService()
        profile.setOnAppBecameActive {
            await gate.suspendUntilReleased()
        }
        var overrides = mocks.unitTestOverrides()
        overrides.profile = profile
        try sdk.setup(
            with: configurationWithoutBackgroundWork(
                apiKey: "notification-lifecycle-key"
            ),
            overrides: overrides
        )

        await MainActor.run {
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidBecomeActive,
                object: nil
            )
        }
        await gate.waitUntilStarted()

        let completion = ShutdownCompletionProbe()
        let shutdown = Task {
            await sdk.shutdown()
            await completion.recordCompletion()
        }
        await gate.cancellation.wait()

        let completedBeforeRelease = await completion.isComplete()
        XCTAssertFalse(completedBeforeRelease)

        // Intake is already closed, so this notification cannot enter the
        // graph whose active transition shutdown is joining.
        await MainActor.run {
            NotificationCenter.default.post(
                name: NuxieSystemNotifications.appDidBecomeActive,
                object: nil
            )
        }

        await gate.release()
        await shutdown.value
        let completedAfterRelease = await completion.isComplete()
        XCTAssertTrue(completedAfterRelease)
    }

    func testShutdownStopsObserverBeforeAwaitingCancelledProfilePrefetch() async {
        let probe = StartupLifecycleProbe(failRefetchAfterRelease: true)
        let profilePrefetch = Task {
            await NuxieSDK.runProfilePrefetch(
                refetch: { try await probe.refetch() },
                recoverProfileDependentState: { await probe.recordRecovery() },
                syncFeatures: { await probe.recordFeatureSync() }
            )
        }
        await probe.waitForRefetch()

        let cleanup = Task {
            await NuxieSDK.stopPurchasesAndAwaitStartupTasks(
                [profilePrefetch],
                stopPurchases: { await probe.recordObserverStopped() }
            )
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        var snapshot = await probe.snapshot()
        XCTAssertTrue(snapshot.stopped)

        await probe.releaseRefetch()
        await cleanup.value
        snapshot = await probe.snapshot()
        XCTAssertTrue(snapshot.stopped)
        XCTAssertEqual(snapshot.recovery, 0)
        XCTAssertEqual(snapshot.featureSync, 0)
    }

    func testOfflineProfileRefreshStillWakesPurchaseRecoveryWithoutFeatureSync() async {
        let probe = StartupLifecycleProbe(failRefetchAfterRelease: true)
        let profilePrefetch = Task {
            await NuxieSDK.runProfilePrefetch(
                refetch: { try await probe.refetch() },
                recoverProfileDependentState: { await probe.recordRecovery() },
                syncFeatures: { await probe.recordFeatureSync() }
            )
        }
        await probe.waitForRefetch()
        await probe.releaseRefetch()
        await profilePrefetch.value

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.recovery, 1)
        XCTAssertEqual(snapshot.featureSync, 0)
        XCTAssertFalse(snapshot.stopped)
    }

    func testSuccessfulProfileRefreshWakesRecoveryThenSyncsFeatures() async {
        let probe = StartupLifecycleProbe()
        let profilePrefetch = Task {
            await NuxieSDK.runProfilePrefetch(
                refetch: { try await probe.refetch() },
                recoverProfileDependentState: { await probe.recordRecovery() },
                syncFeatures: { await probe.recordFeatureSync() }
            )
        }
        await probe.waitForRefetch()
        await probe.releaseRefetch()
        await profilePrefetch.value

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.recovery, 1)
        XCTAssertEqual(snapshot.featureSync, 1)
        XCTAssertFalse(snapshot.stopped)
    }

    func testSetupSnapshotDoesNotFollowBuilderMutation() {
        let configuration = NuxieConfiguration(apiKey: "snapshot-key")
        configuration.environment = .staging
        configuration.testingOverrides.flushAt = 7
        configuration.testingOverrides.featureCacheTTL = 42
        configuration.testingOverrides.presentationDiagnosticsEnabled = true
        configuration.localeIdentifier = "en_US"
        configuration.purchaseHandlingMode = .observer
        let settings = NuxieRuntimeSettings(configuration: configuration)
        let snapshot = NuxieSetupConfiguration(configuration)

        configuration.environment = .development
        configuration.testingOverrides.flushAt = 99
        configuration.testingOverrides.featureCacheTTL = 999
        configuration.testingOverrides.presentationDiagnosticsEnabled = false
        configuration.localeIdentifier = "es_ES"
        configuration.purchaseHandlingMode = .full

        XCTAssertEqual(snapshot.environment, .staging)
        XCTAssertEqual(snapshot.internalConfiguration.flushAt, 7)
        XCTAssertEqual(snapshot.internalConfiguration.featureCacheTTL, 42)
        XCTAssertTrue(snapshot.internalConfiguration.presentationDiagnosticsEnabled)
        XCTAssertEqual(settings.localeIdentifier(), "en_US")
        XCTAssertFalse(snapshot.testStoreEnabled)
        if case .observer = settings.purchaseHandlingMode() {} else {
            XCTFail("runtime purchase mode should keep its setup value")
        }
    }

    func testTestStoreNeedsATestKeyAndADebugBuildOnAnyService() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()

        func testStore(_ apiKey: String, _ environment: Environment = .production) -> NuxieConfiguration {
            let configuration = NuxieConfiguration(apiKey: apiKey)
            configuration.environment = environment
            configuration.testStoreEnabled = true
            configuration.testingOverrides.suppressBackgroundWork = true
            return configuration
        }
        func rejection(_ configuration: NuxieConfiguration, debugBuild: Bool) -> String? {
            var overrides = mocks.unitTestOverrides()
            overrides.debugBuild = debugBuild
            do {
                try sdk.setup(with: configuration, overrides: overrides)
                return nil
            } catch NuxieError.invalidConfiguration(let reason) {
                return reason
            } catch {
                return "\(error)"
            }
        }

#if os(iOS)
        // The key's mode selects test content, so the default service works
        // as well as a local one.
        for environment in [Environment.production, .development] {
            XCTAssertNil(rejection(testStore("pk_test_demo", environment), debugBuild: true))
            XCTAssertTrue(sdk.isSetup)
            await sdk.shutdown()
        }
        XCTAssertEqual(
            rejection(testStore("pk_live_demo"), debugBuild: true),
            "testStoreEnabled requires a pk_test_ API key"
        )
        XCTAssertEqual(
            rejection(testStore("pk_test_demo"), debugBuild: false),
            "testStoreEnabled requires a debug build"
        )
#else
        XCTAssertEqual(
            rejection(testStore("pk_test_demo"), debugBuild: true),
            "testStoreEnabled is supported only on iOS"
        )
#endif
        XCTAssertFalse(sdk.isSetup)
    }

    func testRuntimeSettingsApplyOnlyThroughExplicitControls() async {
        let configuration = NuxieConfiguration(apiKey: "runtime-key")
        configuration.testingOverrides.suppressBackgroundWork = true
        let firstDelegate = MockPurchaseDelegate()
        let secondDelegate = MockPurchaseDelegate()
        configuration.localeIdentifier = "en_US"
        configuration.purchaseDelegate = firstDelegate
        let settings = NuxieRuntimeSettings(configuration: configuration)

        settings.setLocaleIdentifier("fr_FR")
        settings.setPurchaseDelegate(secondDelegate)
        settings.setPurchaseHandlingMode(.observer)

        XCTAssertEqual(settings.localeIdentifier(), "fr_FR")
        XCTAssertTrue(settings.purchaseDelegate() === secondDelegate)
        if case .observer = settings.purchaseHandlingMode() {} else {
            XCTFail("expected observer mode")
        }

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                group.addTask {
                    settings.setLocaleIdentifier("locale-\(index)")
                    _ = settings.localeIdentifier()
                    settings.setPurchaseHandlingMode(index.isMultiple(of: 2) ? .full : .observer)
                    _ = settings.purchaseHandlingMode()
                }
            }
        }
        XCTAssertTrue(settings.localeIdentifier().hasPrefix("locale-"))
    }

    func testSDKLocaleControlFetchesTheNewLocalesProfileAtOnceWhileBuilderMutationIsIgnored() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()
        let configuration = NuxieConfiguration(apiKey: "runtime-key")
        configuration.testingOverrides.suppressBackgroundWork = true
        configuration.localeIdentifier = "en_US"
        var overrides = mocks.unitTestOverrides()
        overrides.profile = nil
        try sdk.setup(with: configuration, overrides: overrides)

        configuration.localeIdentifier = "es_ES"
        _ = try await sdk.core!.profile.refetchProfile()
        let localeAfterBuilderMutation = await mocks.nuxieApi.lastProfileLocale
        XCTAssertEqual(localeAfterBuilderMutation, "en_US")

        try await sdk.setLocaleIdentifier("fr_FR")
        let localeAfterRuntimeControl = await mocks.nuxieApi.lastProfileLocale
        XCTAssertEqual(localeAfterRuntimeControl, "fr_FR")
        await sdk.shutdown()
    }

    /// Journey is told a fetch is running from before the old locale's copy
    /// is withdrawn until the new locale's fetch has settled, so it holds
    /// the customer's events across both.
    func testSDKLocaleControlBracketsTheNewLocalesFetchForJourneys() async throws {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let mocks = MockFactory.shared
        await mocks.resetAll()
        let journeys = LocaleRefetchRecorder(api: mocks.nuxieApi)
        let configuration = NuxieConfiguration(apiKey: "runtime-key")
        configuration.testingOverrides.suppressBackgroundWork = true
        configuration.localeIdentifier = "en_US"
        var overrides = mocks.unitTestOverrides()
        overrides.profile = nil
        overrides.journeys = journeys
        try sdk.setup(with: configuration, overrides: overrides)
        let fetchesBefore = await mocks.nuxieApi.fetchProfileCallCount
        let localeBefore = await mocks.nuxieApi.lastProfileLocale ?? "none"

        try await sdk.setLocaleIdentifier("fr_FR")

        let steps = await journeys.steps
        // The change counts as a fetch around the withdrawal; the profile
        // fetch inside it is bracketed too.
        XCTAssertEqual(steps, [
            "refetch-begin after \(fetchesBefore) fetches, last \(localeBefore)",
            "withdraw after \(fetchesBefore) fetches, last \(localeBefore)",
            "refetch-begin after \(fetchesBefore) fetches, last \(localeBefore)",
            "refetch-settle after \(fetchesBefore + 1) fetches, last fr_FR",
            "refetch-settle after \(fetchesBefore + 1) fetches, last fr_FR",
        ])
        await sdk.shutdown()
    }

    private func assertSetupRejects(
        _ configure: (NuxieConfiguration) -> Void,
        reason expectedReason: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let sdk = NuxieSDK.shared
        await sdk.shutdown()
        let configuration = NuxieConfiguration(apiKey: "configuration-key")
        configure(configuration)

        XCTAssertThrowsError(try sdk.setup(with: configuration), file: file, line: line) { error in
            guard case .invalidConfiguration(let reason) = error as? NuxieError else {
                return XCTFail("expected invalid configuration", file: file, line: line)
            }
            XCTAssertEqual(reason, expectedReason, file: file, line: line)
        }
        XCTAssertFalse(sdk.isSetup, file: file, line: line)
    }

    private func configurationWithoutBackgroundWork(apiKey: String) -> NuxieConfiguration {
        let configuration = NuxieConfiguration(apiKey: apiKey)
        configuration.testingOverrides.suppressBackgroundWork = true
        return configuration
    }
}

/// A Nux runner that hears only where the person is, in order.
@MainActor
private final class PresenceHearingRunner: NuxExperienceRunner {
    private(set) var heard: [Bool] = []

    func begin(_ services: NuxExperienceServices) async {}
    func personIs(_ person: UInt64) {}
    func presence(here: Bool) { heard.append(here) }
    func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: NuxWithdrawal) async {}
    func offer(_ event: NuxEvent) async {}
    func end() async {}
}
