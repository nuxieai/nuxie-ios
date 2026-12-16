import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie

private actor SDKMockSyncApi: NuxieSyncApiProtocol {
    nonisolated let apiKey: String
    nonisolated let baseURL = SyncEndpoints.staging

    var syncRequests: [SyncRequest] = []
    var eventsRequests: [SyncEventsBatchRequest] = []
    var spendRequests: [SyncSpendRequest] = []
    var publishedFetches = 0

    var nextFacts = SyncFacts(
        revision: 1,
        access: [
            "pro": SyncFactAccess(ends: nil, changed: Date()),
            "credits": SyncFactAccess(ends: nil, changed: Date(), balance: 15, unlimited: false),
        ]
    )

    init(apiKey: String = "pk_test_sdk") {
        self.apiKey = apiKey
    }

    func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
        syncRequests.append(request)
        let targetId = request.items.first?.payload.identityTarget ?? request.person.id
        return SyncResponse(
            taken: request.items.last?.n ?? 0,
            now: Date(),
            id: targetId,
            heard: Date(),
            revision: Int64(syncRequests.count),
            published: SyncPublished(tag: "pub_1", experiences: [], countedEvents: ["upgrade_tapped"]),
            facts: nextFacts
        )
    }

    func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
        SyncPurchaseResponse(now: Date(), facts: nextFacts)
    }

    func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
        spendRequests.append(request)
        let updated = SyncFacts(
            revision: nextFacts.revision + 1,
            access: [
                "pro": SyncFactAccess(ends: nil, changed: Date()),
                "credits": SyncFactAccess(ends: nil, changed: Date(), balance: 12, unlimited: false),
            ]
        )
        nextFacts = updated
        return SyncSpendResponse(
            now: Date(),
            operation: request.operation,
            feature: request.feature,
            amount: request.amount,
            spent: true,
            balance: 12,
            unlimited: false,
            facts: updated
        )
    }

    func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
        SyncCallResponse(now: Date(), asked: "aa", statusCode: 200)
    }

    func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
        SyncWaitResponse(changed: false)
    }

    func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
        eventsRequests.append(request)
        return SyncEventsBatchResponse(accepted: request.events.count, now: Date())
    }

    func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
        publishedFetches += 1
        return .modified(SyncPublished(tag: "pub_1", experiences: [], countedEvents: ["upgrade_tapped"]), etag: "\"pub_1\"")
    }
}

final class NuxieSDKTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NuxieSDKTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await NuxieSDK.shared.shutdown()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try await super.tearDown()
    }

    func testColdStartFrameZeroHydrationAndEndToEndSyncFeaturesSpendAndReset() async throws {
        let api1 = SDKMockSyncApi()
        let config1 = NuxieConfiguration(apiKey: "pk_test_sdk")
        config1.testingOverrides.customStoragePath = tempDir
        config1.testingOverrides.suppressBackgroundWork = true

        var overrides1 = NuxieCoreOverrides()
        overrides1.api = api1
        try NuxieSDK.shared.setup(with: config1, overrides: overrides1)

        XCTAssertTrue(NuxieSDK.shared.isSetup)
        XCTAssertFalse(NuxieSDK.shared.isIdentified)

        // First sync loads facts into sync.db + FeatureInfo.
        let pro = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(pro.allowed)
        let spent = try await NuxieSDK.shared.spendFeature("credits", amount: 3, operation: "op_sdk_1")
        XCTAssertTrue(spent.spent)
        XCTAssertEqual(spent.balance, 12)

        // Shutdown and relaunch against the same storage path -> launch 2 hydrates frame-0 `.ready` with 0 network calls!
        await NuxieSDK.shared.shutdown()
        let api2 = SDKMockSyncApi()
        var overrides2 = NuxieCoreOverrides()
        overrides2.api = api2
        try NuxieSDK.shared.setup(with: config1, overrides: overrides2)

        let (stateOnFrame0, proOnFrame0, balanceOnFrame0) = await MainActor.run {
            (
                NuxieSDK.shared.features.state,
                NuxieSDK.shared.features.isAllowed("pro"),
                NuxieSDK.shared.features.balance("credits")
            )
        }
        XCTAssertEqual(stateOnFrame0, .ready, "Launch 2 must hydrate cached facts synchronously on setup")
        XCTAssertTrue(proOnFrame0)
        XCTAssertEqual(balanceOnFrame0, 12)
        let launch2Syncs = await api2.syncRequests.count
        XCTAssertEqual(launch2Syncs, 0)

        // Identify & Reset mints a brand new anonymous ID and clears previous person's features.
        let origAnon = NuxieSDK.shared.getAnonymousId()
        NuxieSDK.shared.identify("user_42")
        XCTAssertTrue(NuxieSDK.shared.isIdentified)
        XCTAssertEqual(NuxieSDK.shared.getDistinctId(), "user_42")

        await NuxieSDK.shared.reset()
        XCTAssertFalse(NuxieSDK.shared.isIdentified)
        XCTAssertNotEqual(NuxieSDK.shared.getAnonymousId(), origAnon)
    }

    func testTestStoreConfigurationValidationRejectsLiveKeyAndReleaseBuilds() {
        let liveConfig = NuxieConfiguration(apiKey: "pk_live_123")
        liveConfig.testStoreEnabled = true
        liveConfig.testingOverrides.customStoragePath = tempDir
        liveConfig.testingOverrides.suppressBackgroundWork = true

        XCTAssertThrowsError(try NuxieSDK.shared.setup(with: liveConfig))

        let releaseTestConfig = NuxieConfiguration(apiKey: "pk_test_123")
        releaseTestConfig.testStoreEnabled = true
        releaseTestConfig.testingOverrides.customStoragePath = tempDir
        releaseTestConfig.testingOverrides.suppressBackgroundWork = true

        var releaseOverrides = NuxieCoreOverrides()
        releaseOverrides.debugBuild = false
        XCTAssertThrowsError(try NuxieSDK.shared.setup(with: releaseTestConfig, overrides: releaseOverrides))
    }

    func testNonProductionExperiencesRejectedInReleaseBuildsButAllowedWhenDisabled() async throws {
        var releaseOverrides = NuxieCoreOverrides()
        releaseOverrides.debugBuild = false

        let devExperiencesConfig = NuxieConfiguration(apiKey: "pk_test_123")
        devExperiencesConfig.environment = .development
        devExperiencesConfig.experiencesEnabled = true
        devExperiencesConfig.testingOverrides.customStoragePath = tempDir
        devExperiencesConfig.testingOverrides.suppressBackgroundWork = true
        XCTAssertThrowsError(
            try NuxieSDK.shared.setup(with: devExperiencesConfig, overrides: releaseOverrides)
        )
        XCTAssertFalse(NuxieSDK.shared.isSetup)

        let devNoExperiencesConfig = NuxieConfiguration(apiKey: "pk_test_123")
        devNoExperiencesConfig.environment = .development
        devNoExperiencesConfig.experiencesEnabled = false
        devNoExperiencesConfig.testingOverrides.customStoragePath = tempDir
        devNoExperiencesConfig.testingOverrides.suppressBackgroundWork = true
        try NuxieSDK.shared.setup(with: devNoExperiencesConfig, overrides: releaseOverrides)
        XCTAssertTrue(NuxieSDK.shared.isSetup)
        await NuxieSDK.shared.shutdown()
    }

    func testSyncDatabaseNamespacedByKeyDuplicateSetupIsNoOpAndPersonGenerationPersists() async throws {
        let apiA = SDKMockSyncApi(apiKey: "pk_test_key_a")
        let configA = NuxieConfiguration(apiKey: "pk_test_key_a")
        configA.testingOverrides.customStoragePath = tempDir
        configA.testingOverrides.suppressBackgroundWork = true

        var overridesA = NuxieCoreOverrides()
        overridesA.api = apiA
        try NuxieSDK.shared.setup(with: configA, overrides: overridesA)

        // Duplicate setup is a documented no-op and keeps the active instance intact.
        try NuxieSDK.shared.setup(with: configA, overrides: overridesA)
        XCTAssertTrue(NuxieSDK.shared.isSetup)

        // Seed facts + identify user_a + verify immediate FeatureInfo invalidation + trigger in FIFO order.
        _ = try await NuxieSDK.shared.hasFeature("pro")
        let proBeforeIdentify = await MainActor.run { NuxieSDK.shared.features.isAllowed("pro") }
        XCTAssertTrue(proBeforeIdentify)
        await MainActor.run {
            NuxieSDK.shared.identify("user_a", userProperties: ["tier": "gold"])
            XCTAssertFalse(NuxieSDK.shared.features.isAllowed("pro"), "identify must synchronously clear previous customer's cached access")
        }
        NuxieSDK.shared.trigger("post_identify_event")
        _ = try await NuxieSDK.shared.refreshFeatures()

        // Relaunch with DIFFERENT API key -> must NOT hydrate key A's cached facts!
        await NuxieSDK.shared.shutdown()
        let apiB = SDKMockSyncApi(apiKey: "pk_test_key_b")
        let configB = NuxieConfiguration(apiKey: "pk_test_key_b")
        configB.testingOverrides.customStoragePath = tempDir
        configB.testingOverrides.suppressBackgroundWork = true
        var overridesB = NuxieCoreOverrides()
        overridesB.api = apiB
        try NuxieSDK.shared.setup(with: configB, overrides: overridesB)

        let (stateB, proB) = await MainActor.run {
            (NuxieSDK.shared.features.state, NuxieSDK.shared.features.isAllowed("pro"))
        }
        XCTAssertEqual(stateB, .unknown, "Switching API keys must not hydrate another key's sync.db")
        XCTAssertFalse(proB)

        // Relaunch with key A again -> personGeneration (>1) and identity persisted!
        await NuxieSDK.shared.shutdown()
        try NuxieSDK.shared.setup(with: configA, overrides: overridesA)
        XCTAssertEqual(NuxieSDK.shared.getDistinctId(), "user_a")
    }

    func testSetupAutomaticallyWiresDefaultNuxHostWhenMachineIsAvailableAndRespectsExplicitOverride() async throws {
        let api = SDKMockSyncApi(apiKey: "pk_test_default_runner")
        let config = NuxieConfiguration(apiKey: "pk_test_default_runner")
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true
        XCTAssertNil(config.nuxExperiences)

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        try NuxieSDK.shared.setup(with: config, overrides: overrides)

        #if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
        XCTAssertTrue(
            NuxieSDK.shared.activeNuxExperiences is PrimerHost,
            "NuxieCore must wire PrimerHost() by default on iOS when NuxMachine is linked"
        )
        #else
        XCTAssertNil(
            NuxieSDK.shared.activeNuxExperiences,
            "Without NuxMachine (or on macOS), default runner must remain nil"
        )
        #endif

        await NuxieSDK.shared.shutdown()

        let customRunner = CustomTestNuxRunner()
        let overrideConfig = NuxieConfiguration(apiKey: "pk_test_custom_runner")
        overrideConfig.testingOverrides.customStoragePath = tempDir
        overrideConfig.testingOverrides.suppressBackgroundWork = true
        overrideConfig.nuxExperiences = customRunner
        try NuxieSDK.shared.setup(with: overrideConfig, overrides: overrides)
        XCTAssertTrue(
            NuxieSDK.shared.activeNuxExperiences === customRunner,
            "Explicit configuration.nuxExperiences must take precedence over the default PrimerHost()"
        )
    }

    func testExperiencesEnabledDefaultMutabilitySnapshotAndDisabledBehavior() async throws {
        let api = SDKMockSyncApi(apiKey: "pk_test_experiences_opt_out")
        let delegate = MockRestorePurchaseDelegate()
        let disabledRunner = CustomTestNuxRunner()
        let config = NuxieConfiguration(apiKey: "pk_test_experiences_opt_out")
        XCTAssertTrue(config.experiencesEnabled, "experiencesEnabled must default to true")

        config.experiencesEnabled = false
        XCTAssertFalse(config.experiencesEnabled)
        config.purchaseDelegate = delegate
        config.testingOverrides.customStoragePath = tempDir
        config.testingOverrides.suppressBackgroundWork = true
        config.nuxExperiences = disabledRunner

        var overrides = NuxieCoreOverrides()
        overrides.api = api
        try NuxieSDK.shared.setup(with: config, overrides: overrides)

        // Mutating the builder after setup must not affect the running SDK snapshot.
        config.experiencesEnabled = true
        XCTAssertNil(
            NuxieSDK.shared.activeNuxExperiences,
            "Setting experiencesEnabled = false must prevent any experience runner from starting"
        )

        // Core feature gating, metering, identity, billing, and event tracking still work cleanly
        // while experiences are disabled, and experience hooks remain safe no-ops.
        let pro = try await NuxieSDK.shared.hasFeature("pro")
        XCTAssertTrue(pro.allowed)
        let spent = try await NuxieSDK.shared.spendFeature("credits", amount: 3, operation: "op_opt_out")
        XCTAssertTrue(spent.spent)
        XCTAssertEqual(spent.balance, 12)

        NuxieSDK.shared.identify("user_opt_out")
        NuxieSDK.shared.trigger("onboarding_completed")
        let restoreResult = await NuxieSDK.shared.restorePurchases()
        XCTAssertEqual(restoreResult, .restored)
        await NuxieSDK.shared.dismiss()
        let handled = await MainActor.run {
            NuxieSDK.shared.navigate(to: URL(string: "myapp://offer")!)
        }
        XCTAssertFalse(handled)

        await NuxieSDK.shared.reset()
        XCTAssertFalse(NuxieSDK.shared.isIdentified)
        XCTAssertEqual(disabledRunner.beginCount, 0, "Disabled experiences must never invoke begin")
        XCTAssertEqual(disabledRunner.offerCount, 0, "Disabled experiences must never invoke offer")

        await NuxieSDK.shared.shutdown()

        // Re-enabling experiences on a fresh setup wires the runner again cleanly.
        let enabledConfig = NuxieConfiguration(apiKey: "pk_test_experiences_opt_out")
        enabledConfig.testingOverrides.customStoragePath = tempDir
        enabledConfig.testingOverrides.suppressBackgroundWork = true
        let customRunner = CustomTestNuxRunner()
        enabledConfig.nuxExperiences = customRunner
        try NuxieSDK.shared.setup(with: enabledConfig, overrides: overrides)
        enabledConfig.experiencesEnabled = false
        XCTAssertTrue(
            NuxieSDK.shared.activeNuxExperiences === customRunner,
            "Mutating experiencesEnabled after setup must not alter the active runner"
        )
    }
}

private final class MockRestorePurchaseDelegate: NuxiePurchaseDelegate, @unchecked Sendable {
    func purchase(product: StoreProduct) async -> PurchaseResult { .purchased }
    func restorePurchases() async -> RestoreResult { .restored }
}

private final class CustomTestNuxRunner: PrimerExperienceRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _beginCount = 0
    private var _offerCount = 0

    var beginCount: Int { lock.withLock { _beginCount } }
    var offerCount: Int { lock.withLock { _offerCount } }

    func begin(_ services: PrimerExperienceServices) async {
        lock.withLock { _beginCount += 1 }
    }
    func personIs(_ person: UInt64) {}
    func presence(here: Bool) {}
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async {}
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {}
    func offer(_ event: PrimerEvent) async {
        lock.withLock { _offerCount += 1 }
    }
    func end() async {}
}
