import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

private actor JourneyProfileSequenceAPI: ProfileFetching {
    enum Item: Sendable {
        case response(ProfileResponse)
        case failure
        /// The server says the copy the request revalidates is unchanged.
        case notModified
    }

    private var items: [Item]
    private var authority: ProfileDeliveryAuthority?
    private(set) var fetchCount = 0

    init(
        _ items: [Item],
        authority: ProfileDeliveryAuthority? = nil
    ) {
        self.items = items
        self.authority = authority
    }

    func setAuthority(_ authority: ProfileDeliveryAuthority?) {
        self.authority = authority
    }

    func fetchProfile(for distinctId: String, locale: String?) async throws -> ProfileResponse {
        _ = distinctId
        _ = locale
        fetchCount += 1
        guard !items.isEmpty else { throw NuxieNetworkError.invalidResponse }
        switch items.removeFirst() {
        case .response(let response): return response
        case .failure: throw URLError(.notConnectedToInternet)
        case .notModified: throw NuxieNetworkError.invalidResponse
        }
    }

    func fetchProfileWithTimeout(
        for distinctId: String,
        locale: String?,
        timeout: TimeInterval
    ) async throws -> ProfileResponse {
        _ = timeout
        return try await fetchProfile(for: distinctId, locale: locale)
    }

    func fetchProfile(
        for distinctId: String,
        locale: String?,
        revalidating validator: ProfileCacheValidator?
    ) async throws -> ProfileFetchResult {
        if validator != nil, case .notModified = items.first {
            items.removeFirst()
            fetchCount += 1
            return .notModified
        }
        let response = try await fetchProfile(
            for: distinctId,
            locale: locale
        )
        return .modified(
            response,
            validator: ProfileCacheValidator(
                rawValue: "\"journey-profile-\(fetchCount)\"",
                authority: authority
            )
        )
    }
}

private actor RecordingJourneyProfileConsumer: JourneyProfileConsuming {
    private(set) var commits: [JourneyProfileCatalog.Snapshot] = []
    private(set) var authorities: [ProfileDeliveryAuthority] = []
    private(set) var withdrawnDistinctIds: [String] = []
    private(set) var clearedDistinctIds: [String] = []
    private(set) var clearAllCount = 0
    /// Fetch brackets and the commits between them, in order.
    private(set) var fetchLog: [String] = []

    func profileDidCommit(
        _ snapshot: JourneyProfileCatalog.Snapshot,
        artifacts: PreparedJourneyArtifacts?,
        authority: ProfileDeliveryAuthority,
        admissionGeneration: UInt64,
        distinctId: String
    ) {
        _ = artifacts
        _ = admissionGeneration
        commits.append(snapshot)
        authorities.append(authority)
        fetchLog.append("commit \(distinctId)")
    }

    func profileRefetchWillBegin(distinctId: String) {
        fetchLog.append("begin \(distinctId)")
    }

    func profileRefetchDidSettle(distinctId: String) {
        fetchLog.append("settle \(distinctId)")
    }

    func profileDidWithdraw(
        authority: ProfileDeliveryAuthority?,
        admissionGeneration: UInt64,
        distinctId: String
    ) {
        _ = authority
        _ = admissionGeneration
        withdrawnDistinctIds.append(distinctId)
    }

    func profileDidClear(
        distinctId: String,
        admissionGeneration: UInt64
    ) {
        _ = admissionGeneration
        clearedDistinctIds.append(distinctId)
    }

    func profileDidClearAll(admissionGeneration: UInt64) {
        _ = admissionGeneration
        clearAllCount += 1
    }
}

/// A Nux runner that records what the profile channel hands it, in order.
private actor RecordingNuxRunner: NuxExperienceRunner {
    enum Call: Equatable {
        case profile(admission: UInt64)
        case withdraw(admission: UInt64, reason: NuxWithdrawal)
    }

    private(set) var calls: [Call] = []
    /// The person key each `profile` call came with.
    private(set) var whose: [UInt64] = []

    func begin(_ services: NuxExperienceServices) async {}
    nonisolated func personIs(_ person: UInt64) {}
    nonisolated func presence(here: Bool) {}
    func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64, admission: UInt64) async {
        calls.append(.profile(admission: admission))
        whose.append(person)
    }
    func withdraw(admission: UInt64, reason: NuxWithdrawal) async {
        calls.append(.withdraw(admission: admission, reason: reason))
    }
    func offer(_ event: NuxEvent) async {}
    func end() async {}
}

/// A Nux runner that holds each withdrawal until it is let go, and records
/// each call as it returns.
private actor HeldNuxRunner: NuxExperienceRunner {
    private(set) var calls: [RecordingNuxRunner.Call] = []
    private var held: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func begin(_ services: NuxExperienceServices) async {}
    nonisolated func personIs(_ person: UInt64) {}
    nonisolated func presence(here: Bool) {}
    func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64, admission: UInt64) async {
        calls.append(.profile(admission: admission))
    }
    func withdraw(admission: UInt64, reason: NuxWithdrawal) async {
        await withCheckedContinuation { continuation in
            held = continuation
            waiting?.resume()
            waiting = nil
        }
        calls.append(.withdraw(admission: admission, reason: reason))
    }
    func offer(_ event: NuxEvent) async {}
    func end() async {}

    func untilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func letGo() {
        held?.resume()
        held = nil
    }
}

/// A Journey consumer that holds each commit until it is let go.
private actor HeldJourneyProfileConsumer: JourneyProfileConsuming {
    private var held: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func profileDidCommit(
        _ snapshot: JourneyProfileCatalog.Snapshot,
        artifacts: PreparedJourneyArtifacts?,
        authority: ProfileDeliveryAuthority,
        admissionGeneration: UInt64,
        distinctId: String
    ) async {
        await withCheckedContinuation { continuation in
            held = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    /// Return once a commit is held.
    func untilHeld() async {
        guard held == nil else { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func letGo() {
        held?.resume()
        held = nil
    }

    func profileDidWithdraw(authority: ProfileDeliveryAuthority?, admissionGeneration: UInt64,
                            distinctId: String) async {}
    func profileDidClear(distinctId: String, admissionGeneration: UInt64) async {}
    func profileDidClearAll(admissionGeneration: UInt64) async {}
}

private actor RejectingHighWaterCommitStore {
    func admitActiveBatch(
        _ candidates: [JourneyReleaseHighWaterKey: JourneyReleaseHighWaterMark]
    ) throws {
        _ = candidates
        throw JourneyReleaseAuthenticationError.replayRejected
    }

    func highWater(
        for key: JourneyReleaseHighWaterKey
    ) -> JourneyReleaseHighWaterMark? {
        _ = key
        return nil
    }
}

extension RejectingHighWaterCommitStore: JourneyReleaseHighWaterStore {}

final class JourneyProfileServiceTests: JourneyTestCase {
    #if (os(iOS) || os(macOS)) && !targetEnvironment(macCatalyst)
    /// Profile admission hands releases to background preparation as
    /// bookkeeping only: the commit lands while the preparer is still held.
    /// A later withdrawal drops the prepared release.
    func testCommitDoesNotWaitForPreparationAndWithdrawalDropsPreparedReleases() async throws {
        let directory = temporaryDirectory()
        defer {
            StubURLProtocol.reset()
            removeTemporaryDirectoryIfPresent(directory)
        }
        let fixture = experiencePreparationRepositoryRoot()
            .appendingPathComponent("Tests/ExperienceRuntimeHostApp/Fixtures/multi-screen")
        let profileBytes = try Data(contentsOf: fixture.appendingPathComponent("profile.json"))
        let profile = try JourneyPlaneProfile.decode(profileBytes)
        let host = try XCTUnwrap(URL(string: profile.delivery.renderBaseUrl)?.host)
        StubURLProtocol.reset()
        try serveSignedFixtureObjects(at: fixture, host: host)
        let firstEntry = try XCTUnwrap(profile.releases.first)
        let authority = ProfileDeliveryAuthority(
            appId: firstEntry.locator.appId,
            environment: firstEntry.locator.environment
        )
        let gate = ConcurrencyProbeGate(holding: .all)
        let experiences = ExperienceService(
            productService: ProductService(),
            eventLog: MockEventLog(),
            transactionServiceProvider: {
                fatalError("preparation needs no transaction service")
            },
            systemEventSink: DiscardingSystemEventSink(),
            releaseStore: JourneyReleaseAcquisitionStore(
                cacheDirectory: directory,
                urlSession: TestURLSessionProvider.createTestSession()
            ),
            automaticPreparation: true,
            preparationCache: probedPreparationCache(gate)
        )
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let runtime = RecordingJourneyProfileConsumer()
        let service = ProfileService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            authorityStore: InMemoryProfileAuthorityBindingStore(),
            identity: identity,
            api: JourneyProfileSequenceAPI(
                [.response(ProfileResponse(planeProfile: profile))],
                authority: authority
            ),
            experiences: experiences,
            journeyProfiles: JourneyProfileCatalog(
                authorizationKeys: try JourneyTrustRoots.keys(for: .development),
                supportedRuntime: JourneyReleaseRuntime.current,
                highWaterStore: InMemoryJourneyReleaseHighWaterStore()
            ),
            journeyRuntime: runtime,
            dateProvider: MockDateProvider(),
            localeProvider: ConfigurationLocaleIdentifierProvider(
                configuredLocale: { "en_US" }
            )
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        await gate.waitForStarts(1)

        let commits = await runtime.commits
        XCTAssertEqual(commits.count, 1)
        let descriptorSHA256 = try XCTUnwrap(commits.first?.releasesByDigest.keys.first)
        let held = await gate.heldCount
        XCTAssertEqual(held, 1, "admission finished while preparation was still held")
        let preparing = await experiences.preparedReleaseStore.cache.status(
            for: descriptorSHA256
        )
        XCTAssertEqual(preparing, .preparing)

        await service.localeDidChange()

        let withdrawn = await experiences.preparedReleaseStore.cache.status(
            for: descriptorSHA256
        )
        XCTAssertEqual(withdrawn, .miss)
        let inspection = await experiences.preparedReleaseStore.inspection()
        XCTAssertEqual(inspection.armed, [])
        await experiences.shutdownPreparation()
    }
    #endif

    func testEmptyDeliveryReplacesDiskCacheAndRestoresAfterOfflineRestart() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let empty = JourneyPlaneProfile(
            schemaVersion: fixture.profile.schemaVersion,
            status: fixture.profile.status,
            delivery: fixture.profile.delivery,
            features: fixture.profile.features,
            facts: fixture.profile.facts,
            armedLegs: [],
            releases: []
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let options = DiskCacheOptions(baseDirectory: directory, subdirectory: "profiles")
        let highWater = InMemoryJourneyReleaseHighWaterStore()
        let authorityStore = InMemoryProfileAuthorityBindingStore()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let runtime = RecordingJourneyProfileConsumer()
        let catalog = try makeCatalog(fixture, store: highWater)
        let writer = makeService(
            cache: try DiskCache<CachedProfile>(options: options),
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile)),
                .failure,
                .response(ProfileResponse(planeProfile: empty)),
            ], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: catalog,
            runtime: runtime,
            authorityStore: authorityStore
        )
        _ = try await writer.refetchProfile(distinctId: "customer")
        await writer.onAppBecameActive()
        let offlineSnapshot = await catalog.snapshot(distinctId: "customer")
        XCTAssertEqual(offlineSnapshot?.profile.armedLegs.count, 1)
        XCTAssertEqual(offlineSnapshot?.releasesByDigest.count, 1)

        await writer.onAppBecameActive()
        let withheldSnapshot = await catalog.snapshot(distinctId: "customer")
        XCTAssertEqual(withheldSnapshot?.profile.armedLegs.count, 0)
        XCTAssertEqual(withheldSnapshot?.releasesByDigest.count, 0)
        let withheldCommits = await runtime.commits
        XCTAssertEqual(withheldCommits.last?.profile.armedLegs.count, 0)

        // A fresh service and DiskCache instance must not recover the obsolete
        // armed profile from disk when the device starts without connectivity.
        let restartedCatalog = try makeCatalog(fixture, store: highWater)
        let restartedRuntime = RecordingJourneyProfileConsumer()
        let reader = makeService(
            cache: try DiskCache<CachedProfile>(options: options),
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .failure,
                .response(ProfileResponse(planeProfile: fixture.profile)),
            ], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: restartedCatalog,
            runtime: restartedRuntime,
            authorityStore: authorityStore
        )
        let cached = await reader.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(cached?.planeProfile.armedLegs.count, 0)
        XCTAssertEqual(cached?.planeProfile.releases.count, 0)
        await reader.onAppBecameActive()
        let stillWithheld = await restartedCatalog.snapshot(distinctId: "customer")
        XCTAssertEqual(stillWithheld?.profile.armedLegs.count, 0)
        XCTAssertEqual(stillWithheld?.releasesByDigest.count, 0)

        await reader.onAppBecameActive()
        let restored = await restartedCatalog.snapshot(distinctId: "customer")
        XCTAssertEqual(restored?.profile.armedLegs.count, 1)
        XCTAssertEqual(restored?.releasesByDigest.count, 1)
        let restoredCommits = await restartedRuntime.commits
        XCTAssertEqual(restoredCommits.last?.profile.armedLegs.count, 1)
        let restoredCache = await reader.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(restoredCache?.planeProfile.releases.count, 1)
    }

    func testForegroundAlwaysRevalidatesFreshCanonicalProfile() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let response = ProfileResponse(planeProfile: fixture.profile)
        let api = JourneyProfileSequenceAPI([
            .response(response),
            .response(response),
        ], authority: fixture.deliveryAuthority)
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: api,
            experiences: MockExperienceService(),
            catalog: try makeCatalog(
                fixture,
                store: InMemoryJourneyReleaseHighWaterStore()
            )
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        let initialFetchCount = await api.fetchCount
        XCTAssertEqual(initialFetchCount, 1)

        await service.onAppBecameActive()

        let foregroundFetchCount = await api.fetchCount
        XCTAssertEqual(foregroundFetchCount, 2)
    }

    func testIdentityChangeWaitsForTheNextProfileSyncPoint() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let api = JourneyProfileSequenceAPI([
            .response(ProfileResponse(planeProfile: fixture.profile)),
        ], authority: fixture.deliveryAuthority)
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: api,
            experiences: MockExperienceService(),
            catalog: try makeCatalog(
                fixture,
                store: InMemoryJourneyReleaseHighWaterStore()
            )
        )

        identity.setDistinctId("customer-b")
        await service.handleUserChange(
            from: "customer-a",
            to: "customer-b",
            samePerson: false
        )

        let identityChangeFetchCount = await api.fetchCount
        XCTAssertEqual(identityChangeFetchCount, 0)
        let profileBeforeForeground = await service.getCachedProfile(
            distinctId: "customer-b"
        )
        XCTAssertNil(profileBeforeForeground)

        await service.onAppBecameActive()

        let foregroundFetchCount = await api.fetchCount
        XCTAssertEqual(foregroundFetchCount, 1)
        let profileAfterForeground = await service.getCachedProfile(
            distinctId: "customer-b"
        )
        XCTAssertEqual(profileAfterForeground?.planeProfile.releases.count, 1)
    }

    func testAdmissionPublishesCanonicalAuthorityAndRejectedReplacementRetainsIt() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let invalid = try fixture.invalidSignatureProfile()
        let api = JourneyProfileSequenceAPI([
            .response(ProfileResponse(planeProfile: fixture.profile)),
            .response(ProfileResponse(planeProfile: invalid)),
            .response(TestJourneyProfile.response()),
        ], authority: fixture.deliveryAuthority)
        let highWater = InMemoryJourneyReleaseHighWaterStore()
        let catalog = try makeCatalog(fixture, store: highWater)
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let experiences = MockExperienceService()
        let runtime = RecordingJourneyProfileConsumer()
        let service = makeService(
            cache: cache,
            identity: identity,
            api: api,
            experiences: experiences,
            catalog: catalog,
            runtime: runtime
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        let currentSnapshot = await catalog.snapshot(distinctId: "customer")
        let current = try XCTUnwrap(currentSnapshot)
        XCTAssertEqual(current.releasesByDigest.count, 1)
        XCTAssertEqual(experiences.committedJourneyReleaseCounts, [1])
        let initialRuntimeCommits = await runtime.commits
        XCTAssertEqual(initialRuntimeCommits.count, 1)
        XCTAssertEqual(initialRuntimeCommits.first?.releasesByDigest.count, 1)
        let initialRuntimeAuthorities = await runtime.authorities
        XCTAssertEqual(initialRuntimeAuthorities, [fixture.deliveryAuthority])

        do {
            _ = try await service.refetchProfile(distinctId: "customer")
            XCTFail("Expected invalid signed replacement rejection")
        } catch {
            XCTAssertEqual(
                error as? JourneyReleaseAuthenticationError,
                .invalidSignature
            )
        }
        let retainedSnapshot = await catalog.snapshot(distinctId: "customer")
        let retained = try XCTUnwrap(retainedSnapshot)
        XCTAssertEqual(retained.releasesByDigest.keys, current.releasesByDigest.keys)
        let retainedProfile = await service.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(retainedProfile?.planeProfile.releases.count, 1)
        let retainedRuntimeCommits = await runtime.commits
        XCTAssertEqual(retainedRuntimeCommits.count, 1)
        XCTAssertEqual(experiences.committedJourneyReleaseCounts, [1])

        _ = try await service.refetchProfile(distinctId: "customer")
        let empty = await catalog.snapshot(distinctId: "customer")
        XCTAssertEqual(empty?.releasesByDigest.count, 0)
        XCTAssertEqual(experiences.committedJourneyReleaseCounts, [1, 0])
        let runtimeCommits = await runtime.commits
        XCTAssertEqual(runtimeCommits.map { $0.profile.releases.count }, [1, 0])
    }

    func testHighWaterCommitFailureDoesNotPublishJourneyProductAuthority() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let experiences = MockExperienceService()
        let runtime = RecordingJourneyProfileConsumer()
        let catalog = try makeCatalog(
            fixture,
            store: RejectingHighWaterCommitStore()
        )
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile))
            ], authority: fixture.deliveryAuthority),
            experiences: experiences,
            catalog: catalog,
            runtime: runtime
        )

        do {
            _ = try await service.refetchProfile(distinctId: "customer")
            XCTFail("Expected replay high-water rejection")
        } catch {
            XCTAssertEqual(
                error as? JourneyReleaseAuthenticationError,
                .replayRejected
            )
        }

        let catalogSnapshot = await catalog.snapshot(distinctId: "customer")
        let runtimeCommits = await runtime.commits
        XCTAssertNil(catalogSnapshot)
        XCTAssertTrue(runtimeCommits.isEmpty)
        XCTAssertTrue(experiences.committedJourneyReleaseCounts.isEmpty)
    }

    func testJourneyPreparationFailureWithholdsCanonicalProfileAuthority() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let experiences = MockExperienceService()
        experiences.journeyArtifactPreparationFailuresRemaining = 1
        let runtime = RecordingJourneyProfileConsumer()
        let catalog = try makeCatalog(
            fixture,
            store: InMemoryJourneyReleaseHighWaterStore()
        )
        let service = makeService(
            cache: cache,
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile))
            ], authority: fixture.deliveryAuthority),
            experiences: experiences,
            catalog: catalog,
            runtime: runtime
        )

        do {
            _ = try await service.refetchProfile(distinctId: "customer")
            XCTFail("Expected required Journey artifact acquisition to fail")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        let catalogSnapshot = await catalog.snapshot(distinctId: "customer")
        let runtimeCommits = await runtime.commits
        let cachedProfile = await cache.retrieve(
            forKey: "customer",
            allowStale: true
        )
        XCTAssertNil(catalogSnapshot)
        XCTAssertTrue(runtimeCommits.isEmpty)
        XCTAssertTrue(experiences.committedJourneyReleaseCounts.isEmpty)
        XCTAssertNil(cachedProfile)
    }

    func testDiskReloadReauthenticatesCanonicalAuthorityWhileOffline() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let highWater = InMemoryJourneyReleaseHighWaterStore()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let authorityStore = InMemoryProfileAuthorityBindingStore()
        let writerCatalog = try makeCatalog(fixture, store: highWater)
        let writer = makeService(
            cache: cache,
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile))
            ], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: writerCatalog,
            authorityStore: authorityStore
        )
        _ = try await writer.refetchProfile(distinctId: "customer")

        let readerCatalog = try makeCatalog(fixture, store: highWater)
        let reader = makeService(
            cache: cache,
            identity: identity,
            api: JourneyProfileSequenceAPI(
                [.failure],
                authority: fixture.deliveryAuthority
            ),
            experiences: MockExperienceService(),
            catalog: readerCatalog,
            authorityStore: authorityStore
        )
        let cached = await reader.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(cached?.planeProfile.releases.count, 1)
        let rehydrated = await readerCatalog.snapshot(distinctId: "customer")
        let snapshot = try XCTUnwrap(rehydrated)
        XCTAssertEqual(snapshot.releasesByDigest.count, 1)
    }

    func testCrossAuthorityReplacementIsRejectedBeforeCacheAndCannotWinAfterRestart() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let authorityStore = InMemoryProfileAuthorityBindingStore()
        let highWater = InMemoryJourneyReleaseHighWaterStore()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let api = JourneyProfileSequenceAPI([
            .response(ProfileResponse(planeProfile: fixture.profile)),
            .response(ProfileResponse(planeProfile: fixture.profile)),
        ], authority: fixture.deliveryAuthority)
        let writer = makeService(
            cache: cache,
            identity: identity,
            api: api,
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: highWater),
            authorityStore: authorityStore
        )
        _ = try await writer.refetchProfile(distinctId: "customer")

        await api.setAuthority(ProfileDeliveryAuthority(
            appId: "other_app",
            environment: fixture.deliveryAuthority.environment
        ))
        do {
            _ = try await writer.refetchProfile(distinctId: "customer")
            XCTFail("Expected cross-authority profile rejection")
        } catch {
            XCTAssertEqual(
                error as? JourneyReleaseAuthenticationError,
                .invalidDescriptor
            )
        }

        let cachedItem = await cache.retrieve(
            forKey: "customer",
            allowStale: true
        )
        XCTAssertEqual(
            cachedItem?.validator?.authority,
            fixture.deliveryAuthority
        )

        let readerCatalog = try makeCatalog(fixture, store: highWater)
        let reader = makeService(
            cache: cache,
            identity: identity,
            api: JourneyProfileSequenceAPI([.failure]),
            experiences: MockExperienceService(),
            catalog: readerCatalog,
            authorityStore: authorityStore
        )
        let restored = await reader.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(restored?.planeProfile.releases.count, 1)
        let restoredSnapshot = await readerCatalog.snapshot(
            distinctId: "customer"
        )
        XCTAssertNotNil(restoredSnapshot)
    }

    func testExpiredCanonicalProfileRemainsInstalledWhileForegroundRevalidationFails() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let dateProvider = MockDateProvider()
        let runtime = RecordingJourneyProfileConsumer()
        let catalog = try makeCatalog(
            fixture,
            store: InMemoryJourneyReleaseHighWaterStore()
        )
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile)),
                .failure,
            ], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: catalog,
            runtime: runtime,
            dateProvider: dateProvider
        )
        _ = try await service.refetchProfile(distinctId: "customer")
        dateProvider.advance(by: 25 * 60 * 60)

        await service.onAppBecameActive()

        let retainedSnapshot = await catalog.snapshot(distinctId: "customer")
        let withdrawnDistinctIds = await runtime.withdrawnDistinctIds
        let retainedProfile = await service.getCachedProfile(
            distinctId: "customer"
        )
        XCTAssertNotNil(retainedSnapshot)
        XCTAssertTrue(withdrawnDistinctIds.isEmpty)
        XCTAssertEqual(retainedProfile?.planeProfile.releases.count, 1)
    }

    /// Every fetch tells Journey when it begins and when it settles, after
    /// the commit of what it fetched, and a failed fetch settles too. While
    /// a customer has no usable copy, Journey holds their events in between.
    func testEveryFetchIsBracketedForJourney() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let runtime = RecordingJourneyProfileConsumer()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([
                .response(ProfileResponse(planeProfile: fixture.profile)),
                .failure,
            ], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            runtime: runtime
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        _ = try? await service.refetchProfile(distinctId: "customer")

        let log = await runtime.fetchLog
        XCTAssertEqual(log, [
            "begin customer", "commit customer", "settle customer",
            "begin customer", "settle customer",
        ])
    }

    func testCancellingProfilePreparationPreservesActiveVideoLease() async throws {
        let directory = temporaryDirectory()
        defer { StubURLProtocol.reset(); removeTemporaryDirectoryIfPresent(directory) }
        let fixture = try JourneyPlaneProfileTestFixture.load(entryKey: "renderedEntry")
        let scene = Data("nux-scene".utf8)
        let video = Data(repeating: 7, count: 200_000)
        let digest = SHA256Provider.hexDigest(video)
        let snapshot = try replacingRenderedArtifact(
            try await authenticatedRenderedSnapshot(fixture), sceneBytes: scene, renderer: "nux",
            assets: [.object([
                "kind": .string("video"), "key": .string("assets/sha256/\(digest).mp4"),
                "sha256": .string(digest), "sizeBytes": .number(Double(video.count)),
                "contentType": .string("video/mp4"), "required": .bool(true),
                "sourceAssetKey": .string("asset:greeting"), "authoredAssetId": .number(1),
                "assetUniqueName": .string("video-greeting-1"), "width": .number(64), "height": .number(32),
                "durationMs": .number(2000), "videoCodec": .string("avc1.42e01e"),
                "audioCodec": .null, "captionTracks": .array([]),
            ])])
        StubURLProtocol.register(matcher: { _ in true }) { request in
            let bytes = request.url?.pathExtension == "mp4" ? video : scene
            return (HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Length": String(bytes.count),
                    "Content-Type": request.url?.pathExtension == "mp4" ? "video/mp4" : "application/vnd.nuxie.scene"])!, bytes)
        }
        let store = JourneyReleaseAcquisitionStore(cacheDirectory: directory,
            urlSession: TestURLSessionProvider.createTestSession())
        let release = try XCTUnwrap(snapshot.releasesByDigest.values.first)
        let prepared = try await store.preparePresentation(release: release,
            delivery: snapshot.profile.delivery, productResolver: { _ in [] })
        let artifact = try await prepared.artifactLoader(prepared.experience, nil, "screen_welcome")
        XCTAssertNotNil(artifact.payload.videoFileLease)
        try await assertPreparationCancellation(trigger: .locale)
        let evictionStore = JourneyReleaseAcquisitionStore(cacheDirectory: directory, maximumCacheBytes: 0)
        try await evictionStore.enforceCacheBudget(protecting: [])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(digest)), video)
        withExtendedLifetime(artifact) {}
    }

    func testSupersedingAdmissionCancelsOnlyObsoletePreparation() async throws {
        try await assertPreparationCancellation(trigger: .supersede)
    }

    func testLocaleChangeCancelsObsoletePreparation() async throws {
        try await assertPreparationCancellation(trigger: .locale)
    }

    func testResetCancelsObsoletePreparation() async throws {
        try await assertPreparationCancellation(trigger: .reset)
    }

    func testClearAllCancelsObsoletePreparation() async throws {
        try await assertPreparationCancellation(trigger: .clearAll)
    }

    func testCallerCancellationReachesPreparation() async throws {
        try await assertPreparationCancellation(trigger: .caller)
    }

    func testCancelledRefreshKeepsCommittedProfileInstalled() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let response = ProfileResponse(planeProfile: fixture.profile)
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let experiences = MockExperienceService()
        let catalog = try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore())
        let service = makeService(cache: InMemoryCachedProfileStore(ttl: nil), identity: identity,
            api: JourneyProfileSequenceAPI([.response(response), .response(response)],
                authority: fixture.deliveryAuthority), experiences: experiences, catalog: catalog)
        _ = try await service.refetchProfile(distinctId: "customer")
        let entered = expectation(description: "Refresh preparation entered")
        let cancelled = expectation(description: "Refresh preparation cancelled")
        let probe = ProfilePreparationCancellationProbe(entered: entered, cancelled: cancelled)
        experiences.journeyArtifactPreparationHandler = { snapshot in
            try await probe.prepare(snapshot)
        }
        let refresh = Task { try await service.refetchProfile(distinctId: "customer") }
        await fulfillment(of: [entered], timeout: 2)
        refresh.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        _ = await refresh.result
        let retained = await catalog.snapshot(distinctId: "customer")
        XCTAssertNotNil(retained)
        XCTAssertEqual(experiences.committedJourneyReleaseCounts.compactMap { $0 }, [1])
    }

    private enum CancellationTrigger { case supersede, locale, reset, clearAll, caller }

    private func assertPreparationCancellation(trigger: CancellationTrigger) async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let response = ProfileResponse(planeProfile: fixture.profile)
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let experiences = MockExperienceService()
        let entered = expectation(description: "Obsolete preparation entered")
        let cancelled = expectation(description: "Obsolete preparation cancelled")
        let probe = ProfilePreparationCancellationProbe(entered: entered, cancelled: cancelled)
        experiences.journeyArtifactPreparationHandler = { snapshot in
            try await probe.prepare(snapshot)
        }
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil), identity: identity,
            api: JourneyProfileSequenceAPI([.response(response), .response(response)],
                authority: fixture.deliveryAuthority),
            experiences: experiences,
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore())
        )
        let obsolete = Task { try await service.refetchProfile(distinctId: "customer") }
        await fulfillment(of: [entered], timeout: 2)
        switch trigger {
        case .supersede:
            _ = try await service.refetchProfile(distinctId: "customer")
        case .locale: await service.localeDidChange()
        case .reset: await service.clearCache(distinctId: "customer")
        case .clearAll: await service.clearAllCache()
        case .caller: obsolete.cancel()
        }
        await fulfillment(of: [cancelled], timeout: 2)
        // Bound cleanup even when the pre-fix implementation fails to cancel.
        obsolete.cancel()
        _ = await obsolete.result
        XCTAssertEqual(experiences.committedJourneyReleaseCounts.compactMap { $0 },
            trigger == .supersede ? [1] : [])
    }

    /// An admitted profile reaches the Nux runner; a locale change withdraws
    /// it, numbered after it.
    func testALocaleChangeWithdrawsTheProfileTheNuxRunnerWasHanded() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let runner = RecordingNuxRunner()
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([.response(ProfileResponse(planeProfile: fixture.profile))],
                                           authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            nuxExperiences: runner
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        await service.localeDidChange()

        let calls = await runner.calls
        guard calls.count == 2, case .profile(let admitted) = calls[0],
              case .withdraw(let withdrawn, .locale) = calls[1] else {
            return XCTFail("the runner heard \(calls)")
        }
        XCTAssertGreaterThan(withdrawn, admitted)
    }

    /// A fetch the server answers unchanged hands the Nux runner the profile
    /// again, as the fetch that admitted it did: a publication whose files
    /// could not be fetched is fetched again on the next refresh.
    func testAnUnchangedProfileIsHandedToTheNuxRunnerAgain() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let runner = RecordingNuxRunner()
        let api = JourneyProfileSequenceAPI([.response(ProfileResponse(planeProfile: fixture.profile)), .notModified],
                                            authority: fixture.deliveryAuthority)
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: api,
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            nuxExperiences: runner
        )

        _ = try await service.refetchProfile(distinctId: "customer")
        _ = try await service.refetchProfile(distinctId: "customer")

        let fetches = await api.fetchCount
        XCTAssertEqual(fetches, 2)
        let calls = await runner.calls
        guard calls.count == 2, case .profile = calls[0], case .profile = calls[1] else {
            return XCTFail("the runner heard \(calls)")
        }
    }

    /// A profile reaches the Nux runner with the person its admission began
    /// for: a reset that keeps the anonymous ID while the fetch is out makes
    /// someone else the person under the same distinct ID, and the profile
    /// still comes with the person who asked for it.
    func testAProfileComesWithThePersonItsAdmissionBeganFor() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.reset(keepAnonymousId: true)
        let consumer = HeldJourneyProfileConsumer()
        let runner = RecordingNuxRunner()
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([.response(ProfileResponse(planeProfile: fixture.profile))],
                                           authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            runtime: consumer,
            nuxExperiences: runner
        )
        let asking = identity.distinctIdAndPerson()

        let admitting = Task { try await service.refetchProfile(distinctId: asking.distinctId) }
        await consumer.untilHeld()
        identity.reset(keepAnonymousId: true)
        let arriving = identity.distinctIdAndPerson()
        XCTAssertEqual(arriving.distinctId, asking.distinctId)
        XCTAssertNotEqual(arriving.person, asking.person)
        await consumer.letGo()
        _ = try await admitting.value

        let whose = await runner.whose
        XCTAssertEqual(whose, [try XCTUnwrap(asking.person)])
    }

    /// Each profile reaches the Nux runner with who it belongs to on the
    /// device, read as its admission begins: when another person's profile
    /// is admitted before the change of person is heard, the runner still
    /// knows it is someone else's.
    func testEachProfileReachesTheNuxRunnerWithThePersonItBelongsTo() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let runner = RecordingNuxRunner()
        let response = ProfileResponse(planeProfile: fixture.profile)
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([.response(response), .response(response)],
                                           authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            nuxExperiences: runner
        )

        _ = try await service.refetchProfile(distinctId: "customer-a")
        identity.setDistinctId("customer-b")
        _ = try await service.refetchProfile(distinctId: "customer-b")

        let whose = await runner.whose
        XCTAssertEqual(whose, [
            MockIdentityService.personKey(of: "customer-a"),
            MockIdentityService.personKey(of: "customer-b"),
        ])
        XCTAssertNotEqual(whose[0], whose[1])
    }

    /// The Nux runner hears a change of person before the arriving person's
    /// profile, even when that profile's fetch settles first: no call
    /// reaches the runner while the one before it is still being heard.
    func testTheNuxRunnerHearsAChangeOfPersonBeforeTheArrivingPersonsProfile() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer-a")
        let runner = HeldNuxRunner()
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([.response(ProfileResponse(planeProfile: fixture.profile))],
                                           authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            nuxExperiences: runner
        )

        identity.setDistinctId("customer-b")
        let changing = Task { await service.handleUserChange(from: "customer-a", to: "customer-b", samePerson: false) }
        await runner.untilHeld()
        let fetching = Task { try await service.refetchProfile(distinctId: "customer-b") }
        // Long enough for the fetch to settle and hand its profile on, were
        // nothing to hold it behind the withdrawal.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await runner.letGo()
        await changing.value
        _ = try await fetching.value

        let calls = await runner.calls
        guard calls.count == 2, case .withdraw(let withdrawn, .personChanged) = calls[0],
              case .profile(let admitted) = calls[1] else {
            return XCTFail("the runner heard \(calls)")
        }
        XCTAssertGreaterThan(admitted, withdrawn)
    }

    /// A change of person withdraws the Nux runner's publications as a
    /// change of person; an identify that only names the person already
    /// there withdraws them as a sign-in.
    func testAChangeOfPersonAndASignInWithdrawForTheirOwnReasons() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("anonymous")
        let runner = RecordingNuxRunner()
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([], authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            nuxExperiences: runner
        )

        identity.setDistinctId("customer-a")
        await service.handleUserChange(from: "anonymous", to: "customer-a", samePerson: true)
        identity.setDistinctId("customer-b")
        await service.handleUserChange(from: "customer-a", to: "customer-b", samePerson: false)

        let calls = await runner.calls
        guard calls.count == 2, case .withdraw(let signedIn, .signedIn) = calls[0],
              case .withdraw(let changed, .personChanged) = calls[1] else {
            return XCTFail("the runner heard \(calls)")
        }
        XCTAssertGreaterThan(changed, signedIn)
    }

    /// An admission superseded while its commit was in flight hands the Nux
    /// runner nothing: the runner hears only the withdrawal that superseded it.
    func testAnAdmissionSupersededDuringItsCommitHandsTheNuxRunnerNothing() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        let consumer = HeldJourneyProfileConsumer()
        let runner = RecordingNuxRunner()
        let service = makeService(
            cache: InMemoryCachedProfileStore(ttl: nil),
            identity: identity,
            api: JourneyProfileSequenceAPI([.response(ProfileResponse(planeProfile: fixture.profile))],
                                           authority: fixture.deliveryAuthority),
            experiences: MockExperienceService(),
            catalog: try makeCatalog(fixture, store: InMemoryJourneyReleaseHighWaterStore()),
            runtime: consumer,
            nuxExperiences: runner
        )

        let admitting = Task { try await service.refetchProfile(distinctId: "customer") }
        await consumer.untilHeld()
        await service.localeDidChange()
        await consumer.letGo()
        _ = try? await admitting.value

        let calls = await runner.calls
        guard calls.count == 1, case .withdraw = calls[0] else {
            return XCTFail("the runner heard \(calls)")
        }
    }

    private func makeService(
        cache: any CachedProfileStore,
        identity: MockIdentityService,
        api: ProfileFetching,
        experiences: MockExperienceService,
        catalog: JourneyProfileCatalog,
        runtime: (any JourneyProfileConsuming)? = nil,
        nuxExperiences: (any NuxExperienceRunner)? = nil,
        dateProvider: MockDateProvider = MockDateProvider(),
        authorityStore: any ProfileAuthorityBindingStore =
            InMemoryProfileAuthorityBindingStore()
    ) -> ProfileService {
        ProfileService(
            cache: cache,
            authorityStore: authorityStore,
            identity: identity,
            api: api,
            experiences: experiences,
            journeyProfiles: catalog,
            journeyRuntime: runtime,
            nuxExperiences: nuxExperiences,
            dateProvider: dateProvider,
            localeProvider: ConfigurationLocaleIdentifierProvider(
                configuredLocale: { "en_US" }
            )
        )
    }

    private func makeCatalog(
        _ fixture: JourneyPlaneProfileTestFixture,
        store: any JourneyReleaseHighWaterStore
    ) throws -> JourneyProfileCatalog {
        JourneyProfileCatalog(
            authorizationKeys: [JourneyPackageAuthorizationKey(
                keyID: "TEST_ONLY_DEV_KEYPAIR",
                ed25519PublicKeyBytes: fixture.publicKey
            )],
            supportedRuntime: JourneyReleaseRuntime.current,
            highWaterStore: store
        )
    }
}

private actor ProfilePreparationCancellationProbe {
    private let entered: XCTestExpectation
    private let cancelled: XCTestExpectation
    private var count = 0

    init(entered: XCTestExpectation, cancelled: XCTestExpectation) {
        self.entered = entered
        self.cancelled = cancelled
    }

    func prepare(_ snapshot: JourneyProfileCatalog.Snapshot?) async throws -> PreparedJourneyProfileArtifacts {
        count += 1
        if count == 1 {
            entered.fulfill()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                cancelled.fulfill()
                throw error
            }
        }
        return PreparedJourneyProfileArtifacts(snapshot: snapshot)
    }
}
