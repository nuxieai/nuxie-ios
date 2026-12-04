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
    private let askBytes = Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x03, 0x01, 0x00])
    private let answerBytes = Data([0x4e, 0x55, 0x58, 0x43, 0x04, 0x03, 0x00, 0x01])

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

    // MARK: Helpers

    private func makeService(
        _ fixture: JourneyPlaneProfileTestFixture,
        api: ProfileFetching,
        runner: AnsweringRunner?,
        cache: any CachedProfileStore = InMemoryCachedProfileStore(ttl: nil),
        authorityStore: any ProfileAuthorityBindingStore = InMemoryProfileAuthorityBindingStore()
    ) throws -> ProfileService {
        let identity = MockIdentityService()
        identity.setDistinctId("customer")
        return ProfileService(
            cache: cache,
            authorityStore: authorityStore,
            identity: identity,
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
            localeProvider: ConfigurationLocaleIdentifierProvider(configuredLocale: { "en_US" })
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
