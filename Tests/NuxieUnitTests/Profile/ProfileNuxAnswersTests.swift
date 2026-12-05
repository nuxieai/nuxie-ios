import Foundation
import XCTest
@_spi(Testing) @testable import Nuxie
@testable import NuxieTestSupport

/// Her Nux answers riding with her profile (part C of UNIV-7755), as the
/// profile channel sends and reads them. The oracle is ingest's contract
/// for `POST /profile`, as the module comment of its profile route states
/// it:
///
/// ```json
/// { "installId": "...", "open": true,
///   "nuxCopies": [ { "experienceId": "...", "planSha256": "<hex>", "body": "<base64 ask bytes>" } ] }
/// ```
///
/// beside `distinct_id`, `locale`, `groups` and `version`, all three left
/// out by an SDK with no Nux runner; and the reply's optional root key
/// `nuxAnswers`, read only from a reply heard from the network in this
/// process and never kept with the profile.
final class ProfileNuxAnswersTests: XCTestCase {
    private let install = UUID(uuidString: "6F0D1D3C-7A55-4C55-9A11-3E2F6C1B9A21")!
    private let plan = String(repeating: "ab", count: 32)
    private let askBytes = Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x05, 0x01, 0x00])
    private let answerBytes = Data([0x4e, 0x55, 0x58, 0x43, 0x04, 0x05, 0x00, 0x01])

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: The request's JSON

    /// The body `POST /profile` sends for `nux`: the API's own request,
    /// caught before it leaves.
    private func sentBody(_ nux: ProfileRequest.Nux?) async throws -> [String: Any] {
        let caught = Caught()
        StubURLProtocol.register(matcher: RequestMatchers.post("/profile"), handler: { request in
            caught.body = request.httpBody
            return (HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, Data())
        })
        let api = NuxieApi(apiKey: "test-api-key", baseURL: URL(string: "https://api.nuxie.test")!,
                           useGzipCompression: false, urlSession: TestURLSessionProvider.createNuxieTestSession())
        _ = try? await api.fetchProfile(for: "test-user", locale: "en_US", revalidating: nil, nux: nux)
        let body = try XCTUnwrap(caught.body, "no profile request was sent")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    /// With no Nux runner the request is as it always was: none of the three
    /// fields.
    func testWithNoRunnerTheRequestHasNoNuxField() async throws {
        let json = try await sentBody(nil)
        XCTAssertEqual(Set(json.keys), ["apiKey", "distinct_id", "locale", "version"])
        XCTAssertEqual(json["distinct_id"] as? String, "test-user")
        XCTAssertEqual(json["locale"] as? String, "en_US")
        XCTAssertEqual(json["version"] as? Int, 1)
    }

    /// A runner with no copy: the install and whether the app is open, and
    /// no `nuxCopies` key.
    func testARunnerWithNoCopySendsTheInstallAndOpenOnly() async throws {
        let json = try await sentBody(ProfileRequest.Nux(installId: install.uuidString, open: false, copies: []))
        XCTAssertEqual(Set(json.keys), ["apiKey", "distinct_id", "locale", "version", "installId", "open"])
        XCTAssertEqual(json["installId"] as? String, "6F0D1D3C-7A55-4C55-9A11-3E2F6C1B9A21")
        // A JSON false, not the number 0.
        XCTAssertTrue((json["open"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true)
        XCTAssertEqual(json["open"] as? Bool, false)
    }

    /// A runner with a copy names it: its Experience, its plan and its ask
    /// bytes in base64, under exactly the contract's three names.
    func testARunnerWithACopyNamesIt() async throws {
        let json = try await sentBody(ProfileRequest.Nux(installId: install.uuidString, open: true, copies: [
            .init(NuxProfileCopy(experienceId: "stillwater", planSha256: plan, body: askBytes)),
        ]))
        XCTAssertEqual(Set(json.keys), ["apiKey", "distinct_id", "locale", "version", "installId", "open", "nuxCopies"])
        XCTAssertEqual(json["open"] as? Bool, true)
        let copies = try XCTUnwrap(json["nuxCopies"] as? [[String: Any]])
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(Set(copies[0].keys), ["experienceId", "planSha256", "body"])
        XCTAssertEqual(copies[0]["experienceId"] as? String, "stillwater")
        XCTAssertEqual(copies[0]["planSha256"] as? String, plan)
        XCTAssertEqual((copies[0]["body"] as? String).flatMap { Data(base64Encoded: $0) }, askBytes)
    }

    /// The asks never name an Experience twice, nor a copy with an empty
    /// field: ingest reads none of the Nux fields of such a request.
    func testTheAsksNameEachExperienceOnceAndNoEmptyCopy() {
        let asks = NuxProfileAsks(round: 1, person: 1, open: true, copies: [
            NuxProfileCopy(experienceId: "a", planSha256: plan, body: askBytes),
            NuxProfileCopy(experienceId: "a", planSha256: plan, body: Data([1])),
            NuxProfileCopy(experienceId: "", planSha256: plan, body: askBytes),
            NuxProfileCopy(experienceId: "b", planSha256: "", body: askBytes),
            NuxProfileCopy(experienceId: "c", planSha256: plan, body: Data()),
            NuxProfileCopy(experienceId: "d", planSha256: plan, body: askBytes),
        ])
        XCTAssertEqual(asks.copies.map(\.experienceId), ["a", "d"])
        XCTAssertEqual(asks.copies.first?.body, askBytes)
    }

    // MARK: The profile channel

    /// An SDK with no runner sends no Nux fields; with a runner, the fields
    /// carry this install's id, as `POST /nux` names it, and what the runner
    /// said.
    func testTheChannelSendsWhatTheRunnerSaysAndNothingWithoutOne() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        let rows: [(String, AnsweringRunner?, ProfileRequest.Nux?)] = [
            ("no runner", nil, nil),
            ("no copy", AnsweringRunner(open: true, copies: []),
             ProfileRequest.Nux(installId: install.uuidString, open: true, copies: [])),
            ("a copy", AnsweringRunner(open: false, copies: [
                NuxProfileCopy(experienceId: "stillwater", planSha256: plan, body: askBytes),
            ]), ProfileRequest.Nux(installId: install.uuidString, open: false, copies: [
                .init(NuxProfileCopy(experienceId: "stillwater", planSha256: plan, body: askBytes)),
            ])),
        ]
        for (name, runner, expected) in rows {
            let api = NuxProfileAPI([.response(ProfileResponse(planeProfile: fixture.profile))],
                                    authority: fixture.deliveryAuthority)
            let service = try makeService(fixture, api: api, runner: runner)
            _ = try await service.refetchProfile(distinctId: "customer")
            let sent = await api.sent
            XCTAssertEqual(sent, [expected], name)
        }
    }

    /// A 200 hands the runner the answers its reply carried, matched to the
    /// asks that went with it, before the profile's Experiences; the profile
    /// kept in memory and in the cache carries none, and the cache's bytes
    /// have no `nuxAnswers`.
    func testA200HandsItsAnswersAndKeepsNone() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var profile = fixture.profile
        let answer = NuxProfileAnswer(experienceId: "stillwater", planSha256: plan, body: answerBytes)
        profile.nuxAnswers = [answer]
        let runner = AnsweringRunner(open: true, copies: [])
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let service = try makeService(fixture, api: NuxProfileAPI([.response(ProfileResponse(planeProfile: profile))],
                                                                  authority: fixture.deliveryAuthority),
                                      runner: runner, cache: cache)
        let returned = try await service.refetchProfile(distinctId: "customer")

        let log = await runner.log
        XCTAssertEqual(log, ["asks 1", "answered 1 stillwater", "profile"])
        XCTAssertEqual(returned.planeProfile.nuxAnswers, [])
        let cached = await service.getCachedProfile(distinctId: "customer")
        XCTAssertEqual(cached?.planeProfile.nuxAnswers, [])
        let retrieved = await cache.retrieve(forKey: "customer", allowStale: true)
        let stored = try XCTUnwrap(retrieved)
        XCTAssertEqual(stored.response.planeProfile.nuxAnswers, [])
        let bytes = try XCTUnwrap(String(data: JSONEncoder().encode(stored), encoding: .utf8))
        XCTAssertFalse(bytes.contains("nuxAnswers"), bytes)
    }

    /// A 304, a failed fetch and a cached profile hand the runner no answer:
    /// only a reply heard from the network carries any. Each round the
    /// channel began still settles, with none.
    func testA304AFailureAndACachedProfileHandNoAnswer() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var profile = fixture.profile
        profile.nuxAnswers = [NuxProfileAnswer(experienceId: "stillwater", planSha256: plan, body: answerBytes)]
        let runner = AnsweringRunner(open: true, copies: [])
        let cache = InMemoryCachedProfileStore(ttl: nil)
        let authority = InMemoryProfileAuthorityBindingStore()
        let service = try makeService(fixture, api: NuxProfileAPI([
            .response(ProfileResponse(planeProfile: profile)), .notModified, .failure,
        ], authority: fixture.deliveryAuthority), runner: runner, cache: cache, authorityStore: authority)
        _ = try await service.refetchProfile(distinctId: "customer")
        _ = try await service.refetchProfile(distinctId: "customer")
        do {
            _ = try await service.refetchProfile(distinctId: "customer")
            XCTFail("the failed fetch returned a profile")
        } catch {}
        let log = await runner.log
        XCTAssertEqual(log, ["asks 1", "answered 1 stillwater", "profile",
                             "asks 2", "answered 2", "profile",
                             "asks 3", "answered 3"])

        // A launch that reads the cached profile hands its Experiences and
        // nothing else.
        let relaunched = AnsweringRunner(open: true, copies: [])
        let again = try makeService(fixture, api: NuxProfileAPI([], authority: fixture.deliveryAuthority),
                                    runner: relaunched, cache: cache, authorityStore: authority)
        let read = await again.getCachedProfile(distinctId: "customer")
        XCTAssertNotNil(read, "the cached profile was not admitted")
        let heard = await relaunched.log
        XCTAssertEqual(heard, ["profile"])
    }

    // MARK: Admission ordering of runner calls

    /// Finding sequence 1 (concurrent asks): when a second refresh supersedes
    /// a first refresh while the first is inside `profileAsks`, `tellNux`
    /// serializes `profileAsks` in admission order so the superseded refresh
    /// cannot begin a round after the current one, hits no network endpoint,
    /// and cannot retire the current fetch's live round.
    func testOverlappingRefreshesSerializeProfileAsksSoSupersededFetchCannotRetireCurrentRound() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var freshProfile = fixture.profile
        freshProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "fresh", planSha256: plan, body: answerBytes)]
        var staleProfile = fixture.profile
        staleProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "stale", planSha256: plan, body: answerBytes)]

        let runner = await MainActor.run { OrderedMainActorRunner(holdFirstAsks: true) }
        let api = GatedProfileAPI(
            [
                .response(ProfileResponse(planeProfile: freshProfile)),
                .response(ProfileResponse(planeProfile: staleProfile)),
            ],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(fixture, api: api, runner: runner)
        _ = await service.getCachedProfile(distinctId: "customer")

        let fetch1 = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        await runner.waitForAsksEntry()

        let fetch2 = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        while await service.latestRequestRevision() < 2 {
            await Task.yield()
        }

        await runner.releaseAsks()
        let firstOutcome = await fetch1.value
        let secondOutcome = await fetch2.value

        switch firstOutcome {
        case .success:
            XCTFail("superseded fetch 1 should have been canceled")
        case .failure(let error):
            XCTAssertTrue(error is ProfileRefreshCancellationError, "unexpected fetch 1 error: \(error)")
        }
        switch secondOutcome {
        case .success:
            break
        case .failure(let error):
            XCTFail("current fetch 2 failed: \(error)")
        }

        let sentCount = await api.sent.count
        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        XCTAssertEqual(sentCount, 1, "superseded fetch 1 should not hit the network")
        XCTAssertEqual(held, ["fresh"],
                       "current fetch's answer was dropped; log=\(log), dropped=\(dropped)")
        XCTAssertEqual(dropped, [], "a round settled after being retired out of order: \(log)")
        // Fetch 1 finished asks 1 before Fetch 2 began asks 2, so Fetch 2's
        // round 2 stayed live and retired round 1.
        let asks1Index = try XCTUnwrap(log.firstIndex(of: "asks 1"))
        let asks2Index = try XCTUnwrap(log.firstIndex(of: "asks 2"))
        XCTAssertLessThan(asks1Index, asks2Index, "asks ran out of admission order: \(log)")
        XCTAssertTrue(log.contains("answered 1"), "superseded fetch 1 must settle its begun round empty: \(log)")
        XCTAssertTrue(log.contains("answered 2 fresh"), "current fetch 2 must deliver its answer: \(log)")
    }

    /// Finding sequence 1 (queued behind an active runner call): a fetch
    /// superseded while waiting for its `tellNux` turn never calls
    /// `profileAsks` and never hits the network.
    func testSupersededFetchQueuedBehindWithdrawNeverBeginsARound() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var freshProfile = fixture.profile
        freshProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "fresh", planSha256: plan, body: answerBytes)]

        let runner = await MainActor.run { OrderedMainActorRunner(holdWithdraw: true) }
        let api = GatedProfileAPI(
            [.response(ProfileResponse(planeProfile: freshProfile))],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(fixture, api: api, runner: runner)
        _ = await service.getCachedProfile(distinctId: "customer")

        let localeTask = Task { await service.localeDidChange() }
        await runner.waitForWithdrawEntry()

        let fetch1 = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        while await service.latestRequestRevision() < 1 {
            await Task.yield()
        }

        let fetch2 = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        while await service.latestRequestRevision() < 2 {
            await Task.yield()
        }

        await runner.releaseWithdraw()
        await localeTask.value
        let firstOutcome = await fetch1.value
        let secondOutcome = await fetch2.value

        switch firstOutcome {
        case .success:
            XCTFail("superseded fetch 1 should have been canceled")
        case .failure(let error):
            XCTAssertTrue(error is ProfileRefreshCancellationError, "unexpected fetch 1 error: \(error)")
        }
        switch secondOutcome {
        case .success:
            break
        case .failure(let error):
            XCTFail("current fetch 2 failed: \(error)")
        }

        let sentCount = await api.sent.count
        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        XCTAssertEqual(sentCount, 1, "superseded fetch 1 should not hit the network")
        XCTAssertEqual(log, [
            "withdraw locale:start",
            "withdraw locale:end",
            "asks 1",
            "answered 1 fresh",
            "profile",
        ])
        XCTAssertEqual(held, ["fresh"])
        XCTAssertEqual(dropped, [])
    }

    /// Finding sequence 2: a queued clearAllCache withdrawal must complete
    /// before a subsequent refetch begins its round, so withdraw(.cleared)
    /// cannot retire the new fetch's live round and drop its answers.
    func testClearAllCacheWithdrawCompletesBeforeFollowingRefetchBeginsARound() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var profile = fixture.profile
        profile.nuxAnswers = [NuxProfileAnswer(experienceId: "stillwater", planSha256: plan, body: answerBytes)]

        let runner = await MainActor.run { OrderedMainActorRunner(holdWithdraw: true) }
        let api = GatedProfileAPI(
            [.response(ProfileResponse(planeProfile: profile))],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(fixture, api: api, runner: runner)
        _ = await service.getCachedProfile(distinctId: "customer")

        let clearTask = Task { await service.clearAllCache() }
        await runner.waitForWithdrawEntry()

        let fetchTask = Task { try await service.refetchProfile(distinctId: "customer") }
        while await service.latestRequestRevision() < 1 {
            await Task.yield()
        }

        await runner.releaseWithdraw()
        await clearTask.value
        _ = try await fetchTask.value

        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        XCTAssertEqual(log, [
            "withdraw cleared:start",
            "withdraw cleared:end",
            "asks 1",
            "answered 1 stillwater",
            "profile",
        ])
        XCTAssertEqual(held, ["stillwater"], "clearAllCache retired the later refetch's live round")
        XCTAssertEqual(dropped, [], "answers were dropped because withdraw(.cleared) ran after asks 1")
    }

    /// Sign-out then sign-in as another person while a fetch for the first
    /// person is in flight: the second person's refetch begins after the
    /// person-change withdrawal and keeps its answers; the first person's
    /// late 200 settles its retired round empty and does not affect the
    /// second person.
    func testSignOutThenSignInAsAnotherPersonWhileFetchIsInFlightDoesNotDropNewPersonsAnswers() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var aliceProfile = fixture.profile
        aliceProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "alice_exp", planSha256: plan, body: answerBytes)]
        var bobProfile = fixture.profile
        bobProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "bob_exp", planSha256: plan, body: answerBytes)]

        let identity = MockIdentityService()
        identity.setDistinctId("alice")
        let runner = await MainActor.run { OrderedMainActorRunner() }
        let api = GatedProfileAPI(
            [
                .gatedResponse(ProfileResponse(planeProfile: aliceProfile)),
                .response(ProfileResponse(planeProfile: bobProfile)),
            ],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(fixture, api: api, runner: runner, identity: identity)
        _ = await service.getCachedProfile(distinctId: "alice")

        let aliceFetch = Task {
            await Result { try await service.refetchProfile(distinctId: "alice") }
        }
        await api.waitForGatedFetch(1)

        // Sign out Alice and sign in as Bob while Alice's HTTP request is in flight.
        identity.reset(keepAnonymousId: false)
        identity.setDistinctId("bob")
        let bobPerson = try XCTUnwrap(identity.person(ifCurrent: "bob"))
        await MainActor.run { runner.personIs(bobPerson) }
        await service.handleUserChange(from: "alice", to: "bob", samePerson: false)

        _ = try await service.refetchProfile(distinctId: "bob")

        // Release Alice's late HTTP 200.
        await api.releaseGatedFetch(1)
        let aliceOutcome = await aliceFetch.value
        switch aliceOutcome {
        case .success:
            XCTFail("Alice's superseded fetch should have been canceled")
        case .failure(let error):
            XCTAssertTrue(error is ProfileRefreshCancellationError, "unexpected error: \(error)")
        }

        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        XCTAssertEqual(held, ["bob_exp"])
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(log, [
            "asks 1",
            "personIs \(bobPerson)",
            "withdraw personChanged",
            "asks 2",
            "answered 2 bob_exp",
            "profile",
            "answered 1",
        ])
    }

    /// A locale change refetch racing an in-flight foreground refetch: the
    /// locale change withdrawal and new-locale refetch run in admission
    /// order, and the stale foreground reply settles empty without dropping
    /// the new locale's answers.
    func testLocaleChangeRefetchRacingForegroundRefetchDeliversNewLocaleAnswers() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var enProfile = fixture.profile
        enProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "en_exp", planSha256: plan, body: answerBytes)]
        var frProfile = fixture.profile
        frProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "fr_exp", planSha256: plan, body: answerBytes)]

        let localeBox = LockedLocale("en_US")
        let runner = await MainActor.run { OrderedMainActorRunner() }
        let api = GatedProfileAPI(
            [
                .gatedResponse(ProfileResponse(planeProfile: enProfile)),
                .response(ProfileResponse(planeProfile: frProfile)),
            ],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(
            fixture,
            api: api,
            runner: runner,
            locale: { localeBox.current }
        )
        _ = await service.getCachedProfile(distinctId: "customer")

        let foregroundFetch = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        await api.waitForGatedFetch(1)

        localeBox.current = "fr_FR"
        await service.localeDidChange()
        _ = try await service.refetchProfile(distinctId: "customer")

        await api.releaseGatedFetch(1)
        let fgOutcome = await foregroundFetch.value
        switch fgOutcome {
        case .success:
            XCTFail("stale foreground fetch should have been canceled")
        case .failure(let error):
            XCTAssertTrue(error is ProfileRefreshCancellationError, "unexpected error: \(error)")
        }

        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        XCTAssertEqual(held, ["fr_exp"])
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(log, [
            "asks 1",
            "withdraw locale",
            "asks 2",
            "answered 2 fr_exp",
            "profile",
            "answered 1",
        ])
    }

    /// A fetch that throws after its asks were begun settles its round empty
    /// (both when running alone and when superseded by a newer fetch, without
    /// disturbing the newer fetch's live round or held answers).
    func testAFetchThatThrowsAfterBeginningAsksSettlesItsRoundAndDoesNotDisturbANewerRound() async throws {
        let fixture = try JourneyPlaneProfileTestFixture.load()
        var freshProfile = fixture.profile
        freshProfile.nuxAnswers = [NuxProfileAnswer(experienceId: "fresh", planSha256: plan, body: answerBytes)]

        let runner = await MainActor.run { OrderedMainActorRunner() }
        let api = GatedProfileAPI(
            [
                .failure,
                .gatedFailure,
                .response(ProfileResponse(planeProfile: freshProfile)),
            ],
            authority: fixture.deliveryAuthority
        )
        let service = try makeService(fixture, api: api, runner: runner)
        _ = await service.getCachedProfile(distinctId: "customer")

        // Part 1: standalone throw settles round 1 empty and clears live round.
        do {
            _ = try await service.refetchProfile(distinctId: "customer")
            XCTFail("expected failing fetch to throw")
        } catch {}
        let liveAfterFirst = await MainActor.run { runner.hasLiveRound }
        XCTAssertFalse(liveAfterFirst, "throwing fetch leaked its live round")

        // Part 2: fetch 2 throws after fetch 3 has already begun and answered.
        let throwingFetch = Task {
            await Result { try await service.refetchProfile(distinctId: "customer") }
        }
        await api.waitForGatedFetch(2)

        _ = try await service.refetchProfile(distinctId: "customer")

        await api.releaseGatedFetch(2)
        let throwingOutcome = await throwingFetch.value
        if case .success = throwingOutcome {
            XCTFail("expected gated failing fetch to throw")
        }

        let log = await MainActor.run { runner.log }
        let held = await MainActor.run { runner.held.map(\.experienceId) }
        let dropped = await MainActor.run { runner.dropped }
        let liveAfterAll = await MainActor.run { runner.hasLiveRound }
        XCTAssertFalse(liveAfterAll)
        XCTAssertEqual(held, ["fresh"])
        XCTAssertEqual(dropped, [])
        XCTAssertEqual(log, [
            "asks 1",
            "answered 1",
            "asks 2",
            "asks 3",
            "answered 3 fresh",
            "profile",
            "answered 2",
        ])
    }

    // MARK: Helpers

    private func makeService(
        _ fixture: JourneyPlaneProfileTestFixture,
        api: ProfileFetching,
        runner: (any NuxExperienceRunner)?,
        identity: MockIdentityService? = nil,
        locale: @escaping @Sendable () -> String = { "en_US" },
        cache: any CachedProfileStore = InMemoryCachedProfileStore(ttl: nil),
        authorityStore: any ProfileAuthorityBindingStore = InMemoryProfileAuthorityBindingStore()
    ) throws -> ProfileService {
        let identityService = identity ?? {
            let service = MockIdentityService()
            service.setDistinctId("customer")
            return service
        }()
        return ProfileService(
            cache: cache,
            authorityStore: authorityStore,
            identity: identityService,
            api: api,
            experiences: MockExperienceService(),
            journeyProfiles: JourneyProfileCatalog(
                authorizationKeys: [JourneyPackageAuthorizationKey(
                    keyID: "TEST_ONLY_DEV_KEYPAIR",
                    ed25519PublicKeyBytes: fixture.publicKey
                )],
                supportedRuntime: JourneyReleaseRuntime.current,
                highWaterStore: InMemoryJourneyReleaseHighWaterStore()
            ),
            nuxExperiences: runner,
            nuxInstall: runner == nil ? nil : install,
            dateProvider: MockDateProvider(),
            localeProvider: ConfigurationLocaleIdentifierProvider(configuredLocale: locale)
        )
    }
}

/// The body a stubbed request carried.
private final class Caught: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    var body: Data? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A profile API that answers in turn with `items`, and records the Nux
/// fields each conditional fetch was asked to send.
private actor NuxProfileAPI: ProfileFetching {
    enum Item: Sendable {
        case response(ProfileResponse)
        case failure
        case notModified
    }

    private var items: [Item]
    private let authority: ProfileDeliveryAuthority
    private var fetches = 0
    private(set) var sent: [ProfileRequest.Nux?] = []

    init(_ items: [Item], authority: ProfileDeliveryAuthority) {
        self.items = items
        self.authority = authority
    }

    func fetchProfile(for distinctId: String, locale: String?) async throws -> ProfileResponse {
        throw NuxieNetworkError.invalidResponse
    }

    func fetchProfileWithTimeout(for distinctId: String, locale: String?, timeout: TimeInterval) async throws
        -> ProfileResponse {
        throw NuxieNetworkError.invalidResponse
    }

    func fetchProfile(for distinctId: String, locale: String?, revalidating validator: ProfileCacheValidator?)
        async throws -> ProfileFetchResult {
        try await fetchProfile(for: distinctId, locale: locale, revalidating: validator, nux: nil)
    }

    func fetchProfile(for distinctId: String, locale: String?, revalidating validator: ProfileCacheValidator?,
                      nux: ProfileRequest.Nux?) async throws -> ProfileFetchResult {
        sent.append(nux)
        fetches += 1
        guard !items.isEmpty else { throw NuxieNetworkError.invalidResponse }
        switch items.removeFirst() {
        case .response(let response):
            return .modified(response, validator: ProfileCacheValidator(rawValue: "\"nux-\(fetches)\"",
                                                                        authority: authority))
        case .failure:
            throw URLError(.notConnectedToInternet)
        case .notModified:
            return .notModified
        }
    }
}

/// A Nux runner that says `open` and `copies` for each profile request,
/// numbering them from 1, and logs what the channel hands it, in order.
private actor AnsweringRunner: NuxExperienceRunner {
    private let open: Bool
    private let copies: [NuxProfileCopy]
    private var rounds: UInt64 = 0
    private(set) var log: [String] = []

    init(open: Bool, copies: [NuxProfileCopy]) {
        self.open = open
        self.copies = copies
    }

    func profileAsks(for person: UInt64) async -> NuxProfileAsks? {
        rounds += 1
        log.append("asks \(rounds)")
        return NuxProfileAsks(round: rounds, person: person, open: open, copies: copies)
    }

    func profileAnswered(_ answers: [NuxProfileAnswer], to asks: NuxProfileAsks) async {
        log.append((["answered \(asks.round)"] + answers.map(\.experienceId)).joined(separator: " "))
    }

    func begin(_ services: NuxExperienceServices) async {}
    nonisolated func personIs(_ person: UInt64) {}
    nonisolated func presence(here: Bool) {}
    func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64, admission: UInt64) async {
        log.append("profile")
    }
    func withdraw(admission: UInt64, reason: NuxWithdrawal) async {
        log.append("withdraw")
    }
    func offer(_ event: NuxEvent) async {}
    func end() async {}
}

/// A lock-protected locale box for deterministic locale-change tests.
private final class LockedLocale: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ initial: String) {
        value = initial
    }

    var current: String {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A MainActor Nux runner (like `NuxHost`) that enforces the one-live-round
/// rule per person and can pause inside `withdraw` or the first `profileAsks`
/// so tests control call ordering without sleeps.
@MainActor
private final class OrderedMainActorRunner: NuxExperienceRunner {
    private let holdWithdraw: Bool
    private let holdFirstAsks: Bool
    private var rounds: UInt64 = 0
    private var live: [UInt64: UInt64] = [:]
    private(set) var held: [NuxProfileAnswer] = []
    private(set) var dropped: [String] = []
    private(set) var log: [String] = []

    var hasLiveRound: Bool { !live.isEmpty }

    private var withdrawEntered = false
    private var withdrawEntryWaiters: [CheckedContinuation<Void, Never>] = []
    private var withdrawRelease: CheckedContinuation<Void, Never>?

    private var asksEntered = false
    private var asksEntryWaiters: [CheckedContinuation<Void, Never>] = []
    private var asksRelease: CheckedContinuation<Void, Never>?

    init(holdWithdraw: Bool = false, holdFirstAsks: Bool = false) {
        self.holdWithdraw = holdWithdraw
        self.holdFirstAsks = holdFirstAsks
    }

    func waitForWithdrawEntry() async {
        guard !withdrawEntered else { return }
        await withCheckedContinuation { withdrawEntryWaiters.append($0) }
    }

    func releaseWithdraw() {
        withdrawRelease?.resume()
        withdrawRelease = nil
    }

    func waitForAsksEntry() async {
        guard !asksEntered else { return }
        await withCheckedContinuation { asksEntryWaiters.append($0) }
    }

    func releaseAsks() {
        asksRelease?.resume()
        asksRelease = nil
    }

    func profileAsks(for person: UInt64) async -> NuxProfileAsks? {
        if holdFirstAsks && !asksEntered {
            asksEntered = true
            let waiters = asksEntryWaiters
            asksEntryWaiters = []
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { asksRelease = $0 }
        }
        rounds += 1
        live[person] = rounds
        held = []
        log.append("asks \(rounds)")
        return NuxProfileAsks(round: rounds, person: person, open: true, copies: [])
    }

    func profileAnswered(_ answers: [NuxProfileAnswer], to asks: NuxProfileAsks) async {
        let entry = (["answered \(asks.round)"] + answers.map(\.experienceId)).joined(separator: " ")
        log.append(entry)
        guard live[asks.person] == asks.round else {
            if !answers.isEmpty { dropped.append(entry) }
            return
        }
        live.removeValue(forKey: asks.person)
        held = answers
    }

    func withdraw(admission: UInt64, reason: NuxWithdrawal) async {
        let label = Self.label(reason)
        if holdWithdraw && !withdrawEntered {
            log.append("withdraw \(label):start")
            withdrawEntered = true
            let waiters = withdrawEntryWaiters
            withdrawEntryWaiters = []
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { withdrawRelease = $0 }
            if reason == .cleared {
                live = [:]
                held = []
            }
            log.append("withdraw \(label):end")
            return
        }
        if reason == .cleared {
            live = [:]
            held = []
        }
        log.append("withdraw \(label)")
    }

    func personIs(_ person: UInt64) {
        live = live.filter { $0.key == person }
        held = []
        log.append("personIs \(person)")
    }

    func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64, admission: UInt64) async {
        log.append("profile")
    }

    func begin(_ services: NuxExperienceServices) async {}
    func presence(here: Bool) {}
    func offer(_ event: NuxEvent) async {}
    func end() async {}

    private static func label(_ reason: NuxWithdrawal) -> String {
        switch reason {
        case .personChanged: "personChanged"
        case .cleared: "cleared"
        case .locale: "locale"
        case .signedIn: "signedIn"
        case .refused: "refused"
        }
    }
}

/// A profile API double that answers queued items in order and can hold
/// specific fetches on a continuation so tests control HTTP completion order
/// without sleeps.
private actor GatedProfileAPI: ProfileFetching {
    enum Item: Sendable {
        case response(ProfileResponse)
        case gatedResponse(ProfileResponse)
        case failure
        case gatedFailure
        case notModified
    }

    private var items: [Item]
    private let authority: ProfileDeliveryAuthority
    private var fetches = 0
    private(set) var sent: [ProfileRequest.Nux?] = []
    private var gatedEntered: Set<Int> = []
    private var gatedEntryWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
    private var gatedReleases: [Int: CheckedContinuation<Void, Never>] = [:]
    private var alreadyReleased: Set<Int> = []

    init(_ items: [Item], authority: ProfileDeliveryAuthority) {
        self.items = items
        self.authority = authority
    }

    func waitForGatedFetch(_ number: Int) async {
        guard !gatedEntered.contains(number) else { return }
        await withCheckedContinuation { gatedEntryWaiters[number, default: []].append($0) }
    }

    func releaseGatedFetch(_ number: Int) {
        if let continuation = gatedReleases.removeValue(forKey: number) {
            continuation.resume()
        } else {
            alreadyReleased.insert(number)
        }
    }

    func fetchProfile(for distinctId: String, locale: String?) async throws -> ProfileResponse {
        throw NuxieNetworkError.invalidResponse
    }

    func fetchProfileWithTimeout(for distinctId: String, locale: String?, timeout: TimeInterval) async throws
        -> ProfileResponse {
        throw NuxieNetworkError.invalidResponse
    }

    func fetchProfile(for distinctId: String, locale: String?, revalidating validator: ProfileCacheValidator?)
        async throws -> ProfileFetchResult {
        try await fetchProfile(for: distinctId, locale: locale, revalidating: validator, nux: nil)
    }

    func fetchProfile(for distinctId: String, locale: String?, revalidating validator: ProfileCacheValidator?,
                      nux: ProfileRequest.Nux?) async throws -> ProfileFetchResult {
        sent.append(nux)
        fetches += 1
        let number = fetches
        guard !items.isEmpty else { throw NuxieNetworkError.invalidResponse }
        switch items.removeFirst() {
        case .response(let response):
            return .modified(response, validator: ProfileCacheValidator(rawValue: "\"nux-\(number)\"",
                                                                        authority: authority))
        case .gatedResponse(let response):
            await holdGate(number)
            return .modified(response, validator: ProfileCacheValidator(rawValue: "\"nux-\(number)\"",
                                                                        authority: authority))
        case .failure:
            throw URLError(.notConnectedToInternet)
        case .gatedFailure:
            await holdGate(number)
            throw URLError(.notConnectedToInternet)
        case .notModified:
            return .notModified
        }
    }

    private func holdGate(_ number: Int) async {
        gatedEntered.insert(number)
        let waiters = gatedEntryWaiters.removeValue(forKey: number) ?? []
        waiters.forEach { $0.resume() }
        if alreadyReleased.remove(number) != nil { return }
        await withCheckedContinuation { gatedReleases[number] = $0 }
    }
}
