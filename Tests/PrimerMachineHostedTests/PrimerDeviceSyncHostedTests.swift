#if os(iOS) && !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
@_spi(Testing) @testable import Nuxie
@testable import PrimerMachine
import PrimerMachineTestSupport
import UIKit
import XCTest

/// End-to-end hosted tests for `PrimerHost` + `PrimerDevice` speaking `POST /v1/sync`
/// and `POST /v1/call` through `SyncCoordinator` (`PrimerSyncChannel`).
@MainActor
final class PrimerDeviceSyncHostedTests: XCTestCase {
    private var directory: URL!
    private var window: UIWindow?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nux-device-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private struct NoStore: PrimerStoreService {
        func product(id: String) async throws -> PrimerStoreProduct? { nil }
        func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            .failed
        }
        func restore(for person: UInt64) async -> PrimerPurchaseStatus { .failed }
    }

    private struct NoTracks: PrimerTrackService {
        func capture(_ track: PrimerTrack) async -> Bool { true }
    }

    private struct FailingTracks: PrimerTrackService {
        func capture(_ track: PrimerTrack) async -> Bool { false }
    }

    private struct EmptyByteSource: PrimerMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw PrimerMachineByteSourceFault.noFile(path)
        }
    }

    private func waitAsync(
        _ what: String,
        seconds: Double = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("timed out waiting for: \(what)", file: file, line: line)
    }

    private var files: PrimerFiles {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrimerFolderNetwork.self]
        return PrimerFiles(
            directory: directory.appendingPathComponent("files", isDirectory: true),
            session: URLSession(configuration: config)
        )
    }

    /// Conversation v5 vectors matching `PrimerWalkTests.Vectors`.
    private enum Vectors {
        static let answerCurrentHex = "50524d4304050001000001070000000000000000000000"
        static let answerNotCurrentHex = "50524d4304050000010200000000000000010000000000"

        static func askedBookingReplyHex(id: String) -> String {
            var bytes = SyncHex.decode("50524d4305050001010100000003")!
            let utf8 = Data(id.utf8)
            var length = UInt32(utf8.count).littleEndian
            bytes.append(Data(bytes: &length, count: 4))
            bytes.append(utf8)
            return SyncHex.encode(bytes)
        }
    }

    private actor MockDeviceApi: NuxieSyncApiProtocol {
        nonisolated let apiKey = "pk_test_device_sync"
        nonisolated let baseURL = URL(string: "https://sdk.nuxie.dev")!

        var syncRequests: [SyncRequest] = []
        var callRequests: [SyncCallRequest] = []
        var requestOrder: [String] = []

        private var nextRevision: Int64 = 1
        private var lastTaken: Int64 = 0
        private var published: SyncPublished?
        private var assetBaseUrl: String?
        private var answers: [String: SyncPlanAnswer] = [:]
        private var records: [SyncRecord] = []
        private var failWithGone = false
        private var failWithPayloadTooLargeWhenHaveNonEmpty = false
        private var forcedDistinctId: String?
        private var onSyncHook: (@Sendable (SyncRequest) -> Void)?
        private var callHandler: (@Sendable (SyncCallRequest) throws -> SyncCallResponse)?

        func configure(
            published: SyncPublished? = nil,
            assetBaseUrl: String? = nil,
            answers: [String: SyncPlanAnswer] = [:],
            records: [SyncRecord] = []
        ) {
            self.published = published
            self.assetBaseUrl = assetBaseUrl
            self.answers = answers
            self.records = records
            self.nextRevision += 1
        }

        func setAnswers(_ answers: [String: SyncPlanAnswer]) {
            self.answers = answers
            self.nextRevision += 1
        }

        func setRecords(_ records: [SyncRecord]) {
            self.records = records
            self.nextRevision += 1
        }

        func setFailWithGone(_ gone: Bool) {
            self.failWithGone = gone
        }

        func setFailWithPayloadTooLargeWhenHaveNonEmpty(_ fail: Bool) {
            self.failWithPayloadTooLargeWhenHaveNonEmpty = fail
        }

        func setForcedDistinctId(_ distinctId: String?) {
            self.forcedDistinctId = distinctId
        }

        func setOnSyncHook(_ hook: (@Sendable (SyncRequest) -> Void)?) {
            self.onSyncHook = hook
        }

        func setCallHandler(_ handler: (@Sendable (SyncCallRequest) throws -> SyncCallResponse)?) {
            self.callHandler = handler
        }

        func sync(_ request: SyncRequest, baseURL: URL?) async throws -> SyncResponse {
            syncRequests.append(request)
            requestOrder.append("sync:\(request.items.map(\.payload.kindName).joined(separator: ","))")
            onSyncHook?(request)
            if failWithGone {
                throw NuxieSyncApiError.gone(message: "customer deleted")
            }
            if failWithPayloadTooLargeWhenHaveNonEmpty, !(request.have ?? []).isEmpty {
                throw NuxieSyncApiError.payloadTooLarge(message: "have too large")
            }
            if let highest = request.items.map(\.n).max() {
                lastTaken = max(lastTaken, highest)
            }
            let sendPublished = (published != nil && request.published != published?.tag) ? published : nil
            return SyncResponse(
                taken: lastTaken,
                now: Date(),
                id: forcedDistinctId ?? request.person.id,
                heard: nil,
                revision: nextRevision,
                records: records,
                answers: answers,
                published: sendPublished,
                facts: nil,
                home: nil,
                assetBaseUrl: assetBaseUrl
            )
        }

        func purchase(_ request: SyncPurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
            SyncPurchaseResponse(now: Date(), facts: nil)
        }

        func testStorePurchase(_ request: SyncTestStorePurchaseRequest, baseURL: URL?) async throws -> SyncPurchaseResponse {
            SyncPurchaseResponse(now: Date(), facts: nil)
        }

        func spend(_ request: SyncSpendRequest, baseURL: URL?) async throws -> SyncSpendResponse {
            SyncSpendResponse(
                now: Date(),
                operation: request.operation,
                feature: request.feature,
                amount: request.amount,
                spent: true,
                reason: nil,
                balance: 0,
                unlimited: true,
                facts: nil
            )
        }

        func call(_ request: SyncCallRequest, baseURL: URL?) async throws -> SyncCallResponse {
            callRequests.append(request)
            requestOrder.append("call:\(request.send)")
            if let callHandler {
                return try callHandler(request)
            }
            throw NuxieSyncApiError.serviceUnavailable(retryAfter: nil, message: "no call handler")
        }

        func wait(install: UUID, revision: Int64, baseURL: URL?) async throws -> SyncWaitResponse {
            SyncWaitResponse(changed: false)
        }

        func sendEvents(_ request: SyncEventsBatchRequest) async throws -> SyncEventsBatchResponse {
            throw NuxieSyncApiError.notFound(message: "no edge events")
        }

        func fetchPublished(ifNoneMatch: String?) async throws -> SyncPublishedFetchResult {
            .notModified(etag: ifNoneMatch)
        }
    }

    private func makeCoordinator(api: MockDeviceApi) throws -> (SyncCoordinator, UUID) {
        let dbURL = directory.appendingPathComponent("sync-test.db")
        let store = try SyncStore(databaseURL: dbURL, initialDistinctId: "anon-device-sync")
        let coordinator = SyncCoordinator(api: api, store: store)
        return (coordinator, UUID())
    }

    private func devicePublished(
        for folderNames: [String],
        tag: String = "tag-v1"
    ) throws -> (published: SyncPublished, assetBase: String, publications: [PrimerPublication]) {
        let bytes = try bytesFolder(folderNames[0]).deletingLastPathComponent()
        try PrimerFolderNetwork.serve(folderNames, under: bytes)
        let publications = try PrimerFixture.publications(folderNames, under: bytes)
        let entries = publications.map { pub in
            SyncPublishedExperience(
                experience: pub.experienceId,
                version: pub.experienceVersionId,
                manifest: SyncPublishedManifest(
                    plan: SyncPublishedFile(
                        key: pub.plan.key,
                        sha256: pub.plan.sha256,
                        sizeBytes: pub.plan.sizeBytes
                    ),
                    views: SyncPublishedFile(
                        key: pub.views.key,
                        sha256: pub.views.sha256,
                        sizeBytes: pub.views.sizeBytes
                    ),
                    assets: pub.assets.map {
                        SyncPublishedAsset(
                            path: $0.path,
                            kind: $0.kind,
                            key: $0.key,
                            sha256: $0.sha256,
                            sizeBytes: $0.sizeBytes,
                            contentType: $0.contentType
                        )
                    },
                    experienceId: pub.experienceId,
                    experienceVersionId: pub.experienceVersionId,
                    versionNumber: pub.versionNumber,
                    environment: pub.environment,
                    appPlatformId: pub.appPlatformId,
                    buildId: pub.buildId
                )
            )
        }
        return (
            SyncPublished(tag: tag, experiences: entries, countedEvents: [], assetBaseUrl: nil),
            "https://\(PrimerFolderNetwork.host)/",
            publications
        )
    }

    func testPublishedAndAssetBaseUrlStartExperienceSyncSaidReportsAndReportHave() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        host.personIs(1, distinctId: "anon-device-sync")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        // Trigger initial sync so `published` + top-level `asset_base_url` flow via `stateUpdates`.
        _ = try await coordinator.sync(open: true)

        // Wait until launch walk posts `word` through `POST /v1/sync`.
        try await waitAsync("launch walk synced word item") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, let exp, let plan, _) = item.payload {
                        return exp == nil && plan == nil
                    }
                    return false
                }
            }
        }

        // Offer `opened` -> sheet presents -> `Said::Start` synced with experience + plan SHA-256.
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 1))
        try await waitUntil("sheet is presented") { presenting.presentedViewController != nil }

        try await waitAsync("start Said synced via /v1/sync") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.start, let exp, let plan, _) = item.payload {
                        return exp == pub.experienceId && plan == pub.plan.sha256
                    }
                    return false
                }
            }
        }

        // A subsequent sync populates `have` with the live held copy (id, generation, entry).
        _ = try await coordinator.sync(open: true)
        let syncRequests = await api.syncRequests
        let lastRequest = try XCTUnwrap(syncRequests.last)
        let held = try XCTUnwrap(lastRequest.have?.first { $0.experience == pub.experienceId })
        XCTAssertGreaterThan(held.id, 0)
        XCTAssertEqual(held.generation, 0)
        XCTAssertNotNil(held.entry)

        await host.end()
    }

    func testMismatchedPlanAnswerIsIgnoredAndMatchingPlanNotCurrentLetsCopyGo() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        host.personIs(1, distinctId: "anon-device-sync")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        _ = try await coordinator.sync(open: true)
        try await waitAsync("launch walk synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 1))
        try await waitUntil("sheet is presented") { presenting.presentedViewController != nil }
        try await waitAsync("start synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.start, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        // Send a `not-current` answer tagged with a DIFFERENT plan SHA-256: must be ignored!
        await api.setAnswers([
            pub.experienceId: SyncPlanAnswer(
                plan: String(repeating: "f", count: 64),
                answer: Vectors.answerNotCurrentHex
            )
        ])
        _ = try await coordinator.sync(open: true)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotNil(presenting.presentedViewController, "mismatched plan answer must not dismiss record")

        // Now send `not-current` tagged with the MATCHING plan SHA-256: record must be let go!
        await api.setAnswers([
            pub.experienceId: SyncPlanAnswer(
                plan: pub.plan.sha256,
                answer: Vectors.answerNotCurrentHex
            )
        ])
        _ = try await coordinator.sync(open: true)
        try await waitUntil("matching not-current answer dismissed record") {
            presenting.presentedViewController == nil
        }

        await host.end()
    }

    func testTombstonedSyncClosesRunningExperienceAndWipesDisks() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        host.personIs(1, distinctId: "anon-device-sync")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        _ = try await coordinator.sync(open: true)
        try await waitAsync("launch synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 1))
        try await waitUntil("sheet is presented") { presenting.presentedViewController != nil }

        // Server returns 410 Gone -> coordinator tombstones -> host ends running record.
        await api.setFailWithGone(true)
        do {
            _ = try await coordinator.sync(open: true)
            XCTFail("expected 410 Gone")
        } catch let error as NuxieSyncApiError {
            guard case .gone = error else {
                XCTFail("unexpected error: \(error)")
                return
            }
        }

        try await waitUntil("410 Gone closed running Experience") {
            presenting.presentedViewController == nil
        }

        await host.end()
    }

    func testServerCallFlushesStartBeforePostingV1CallAndDeliversAskedReply() async throws {
        let source = """
        routes nav
          page "/"

        shape Booking
          id: string

        send server book(email: string): Booking

        event client opened()

        component Booker
          state booked_id = ""
          mutation booked: Booking  then confirmed

          on opened
            open

          action open
            nav = push(nav, path("page"))
            send booked = book(email="ana@example.com")

          action confirmed
            match booked
              case some(done)
                booked_id = done.id
              case none
                booked_id = ""

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            column padding=24
              text "Booking"
        """

        let expId = "exp_booker_sync"
        let compiled = try PrimerMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: expId,
            version: 1
        )
        let planSHA = String(repeating: "1", count: 64)
        let viewsSHA = String(repeating: "2", count: 64)

        let api = MockDeviceApi()
        await api.configure(
            published: nil,
            assetBaseUrl: nil,
            answers: [
                expId: SyncPlanAnswer(plan: planSHA, answer: Vectors.answerCurrentHex)
            ]
        )
        await api.setCallHandler { request in
            XCTAssertEqual(request.experience, expId)
            XCTAssertEqual(request.send, "book")
            XCTAssertEqual(request.arguments["email"]?.value as? String, "ana@example.com")
            return SyncCallResponse(
                now: Date(),
                asked: Vectors.askedBookingReplyHex(id: "bk_777"),
                statusCode: 200
            )
        }

        let (coordinator, _) = try makeCoordinator(api: api)
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)
        let kept = PrimerDisk.Kept(person: 1, experience: expId, plan: planSHA)
        let disk = PrimerDisk(directory: directory.appendingPathComponent("disk", isDirectory: true))
        let device = try PrimerDevice(
            kept: kept,
            viewsSHA256: viewsSHA,
            openSession: {
                try PrimerMachineSession(
                    files: [("main.pr", source)],
                    assets: [],
                    root: "main",
                    app: "app",
                    experience: expId,
                    version: 1
                )
            },
            transport: PrimerNoServer(),
            syncChannel: channel,
            allowedDeviceDistinctIds: { ["anon-device-sync"] },
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: 1,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )

        device.launch()
        try await waitAsync("device launch walk synced word") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let presenter = PrimerMachineSheetPresenter(host: presenting) { _ in }
        await device.free(for: presenter)
        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = device.lend(to: presenter) { session in
                PrimerMachineEdge(
                    session: session,
                    store: PrimerMachineStandInStore(),
                    bytes: EmptyByteSource(),
                    keepDisk: device.keepDisk(),
                    tracked: device.tracked(),
                    serverCall: device.postServerCall(),
                    onReport: onReport
                )
            }
            return (edge, compiled)
        }
        if case .open = presenter.status.record {
            // Expected
        } else {
            XCTFail("record status after start: \(presenter.status.record)")
        }

        // Wait for `POST /v1/call` to arrive and verify `start` was flushed via `POST /v1/sync` BEFORE `/v1/call`.
        try await waitAsync("POST /v1/call completed") {
            let calls = await api.callRequests
            return calls.count == 1
        }
        let order = await api.requestOrder
        let firstStartSync = try XCTUnwrap(
            order.firstIndex { $0.hasPrefix("sync:") && $0.contains("start") },
            "missing start sync in order: \(order)"
        )
        let firstCall = try XCTUnwrap(order.firstIndex { $0 == "call:book" }, "missing call:book in order: \(order)")
        XCTAssertLessThan(firstStartSync, firstCall, "Said::Start must sync before POST /v1/call: \(order)")

        // Verify the session applied `Asked::Reply` and settled the server call.
        try await waitAsync("booked_id updated from /v1/call Asked reply") {
            await device.holdingLane {}
            return device.trackedCallAttemptsCount == 0
        }
        XCTAssertEqual(device.trackedCallAttemptsCount, 0)

        presenter.end()
        device.recordOver(of: presenter)
        device.end()
    }

    func testCrossPersonSnapshotsDoNotLeakToNewPerson() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.setForcedDistinctId("alice")
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        // Seed cached snapshot for Alice before host begins.
        _ = try await coordinator.sync(open: true)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        // Host starts directly on Bob (person 2): Alice's replayed snapshot must be ignored.
        host.personIs(2, distinctId: "bob")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        try await Task.sleep(nanoseconds: 250_000_000)
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 2))
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(presenting.presentedViewController, "Alice's snapshot must not open an Experience for Bob")

        // Once the server returns Bob's snapshot, Bob's Experience opens and presents cleanly.
        await api.setForcedDistinctId("bob")
        _ = try await coordinator.sync(open: true)
        try await waitAsync("Bob's launch walk synced word") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }
        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(10), values: [:], person: 2))
        try await waitUntil("Bob's sheet is presented") { presenting.presentedViewController != nil }

        // A late stale not-current answer belonging to Alice must NOT dismiss Bob's running sheet.
        await api.setForcedDistinctId("alice")
        await api.setAnswers([
            pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerNotCurrentHex)
        ])
        _ = try await coordinator.sync(open: true)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotNil(presenting.presentedViewController, "Alice's stale not-current answer must not dismiss Bob's copy")

        await host.end()
    }

    func testOmittedHaveAnswersDoNotDismissLiveCopy() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        host.personIs(1, distinctId: "anon-device-sync")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        _ = try await coordinator.sync(open: true)
        try await waitAsync("launch synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 1))
        try await waitUntil("sheet is presented") { presenting.presentedViewController != nil }
        try await waitAsync("start synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.start, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        // Force 413 when `have` is non-empty so coordinator sheds `have` and receives a `not-current` answer.
        await api.setFailWithPayloadTooLargeWhenHaveNonEmpty(true)
        await api.setAnswers([
            pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerNotCurrentHex)
        ])
        let omittedSnap = try await coordinator.sync(open: true)
        XCTAssertTrue(omittedSnap.answersOmittedHave)
        XCTAssertEqual(omittedSnap.answersSyncSequence, 0)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotNil(presenting.presentedViewController, "answers from an omitted-have 413 retry must not dismiss a live copy")

        await host.end()
    }

    func testTrackCaptureFailureDoesNotBlockServerCall() async throws {
        let source = """
        use track from "nuxie/person"

        routes nav
          page "/"

        shape Booking
          id: string

        send server book(email: string): Booking

        event client opened()

        component Booker
          state booked_id = ""
          mutation booked: Booking  then confirmed

          on opened
            open

          action open
            track("booking_started")
            nav = push(nav, path("page"))
            send booked = book(email="track@example.com")

          action confirmed
            match booked
              case some(done)
                booked_id = done.id
              case none
                booked_id = ""

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            column padding=24
              text "Booking"
        """

        let expId = "exp_track_fail_call"
        let compiled = try PrimerMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: expId,
            version: 1
        )
        let planSHA = String(repeating: "3", count: 64)
        let viewsSHA = String(repeating: "4", count: 64)

        let api = MockDeviceApi()
        await api.configure(
            published: nil,
            assetBaseUrl: nil,
            answers: [
                expId: SyncPlanAnswer(plan: planSHA, answer: Vectors.answerCurrentHex)
            ]
        )
        await api.setCallHandler { _ in
            SyncCallResponse(
                now: Date(),
                asked: Vectors.askedBookingReplyHex(id: "bk_track_ok"),
                statusCode: 200
            )
        }

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)
        let kept = PrimerDisk.Kept(person: 1, experience: expId, plan: planSHA)
        let disk = PrimerDisk(directory: directory.appendingPathComponent("disk", isDirectory: true))
        let failingTracks = PrimerTracks(service: FailingTracks(), install: installId)
        let device = try PrimerDevice(
            kept: kept,
            viewsSHA256: viewsSHA,
            openSession: {
                try PrimerMachineSession(
                    files: [("main.pr", source)],
                    assets: [],
                    root: "main",
                    app: "app",
                    experience: expId,
                    version: 1
                )
            },
            transport: PrimerNoServer(),
            syncChannel: channel,
            allowedDeviceDistinctIds: { ["anon-device-sync"] },
            disk: disk,
            tracks: failingTracks,
            refusal: PrimerRefusal(),
            askWait: 1,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )

        device.launch()
        try await waitAsync("launch synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let presenter = PrimerMachineSheetPresenter(host: presenting) { _ in }
        await device.free(for: presenter)
        await presenter.start(.event("opened", values: [])) { onReport in
            let edge = device.lend(to: presenter) { session in
                PrimerMachineEdge(
                    session: session,
                    store: PrimerMachineStandInStore(),
                    bytes: EmptyByteSource(),
                    keepDisk: device.keepDisk(),
                    tracked: device.tracked(),
                    serverCall: device.postServerCall(),
                    onReport: onReport
                )
            }
            return (edge, compiled)
        }

        // Even though local track capture fails (`FailingTracks`), `POST /v1/sync` succeeded
        // so `POST /v1/call` must STILL execute and deliver the server reply.
        try await waitAsync("POST /v1/call completed despite track capture failure") {
            let calls = await api.callRequests
            return calls.count == 1
        }
        try await waitAsync("call settled after Asked reply") {
            await device.holdingLane {}
            return device.trackedCallAttemptsCount == 0
        }

        presenter.end()
        device.recordOver(of: presenter)
        device.end()
        await failingTracks.drain()
    }

    func testFailedDiskWriteAfterTakenKeepsDedupEntriesAcrossRelaunch() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let storeURL = directory.appendingPathComponent("failed-disk-sync.sqlite")
        let store = try SyncStore(databaseURL: storeURL, initialDistinctId: "anon-device-sync")
        let coordinator = SyncCoordinator(api: api, store: store)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let bytes = try bytesFolder("two-starts-first")
        let planBytes = try Data(contentsOf: bytes.appendingPathComponent("plan.bin"))
        let viewsBytes = try Data(contentsOf: bytes.appendingPathComponent("views.bin"))
        let diskDir = directory.appendingPathComponent("readonly-disk", isDirectory: true)
        try FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
        let disk = PrimerDisk(directory: diskDir)
        let kept = PrimerDisk.Kept(person: 1, experience: pub.experienceId, plan: pub.plan.sha256)

        // First launch: writes initial disk + .about with sessionId and installId.
        let seedDevice = try PrimerDevice(
            kept: kept,
            plan: planBytes,
            views: viewsBytes,
            viewsSHA256: pub.views.sha256,
            transport: PrimerNoServer(),
            syncChannel: channel,
            deviceInstallId: installId,
            allowedDeviceDistinctIds: { ["anon-device-sync"] },
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: 1,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        seedDevice.launch()
        try await waitAsync("seed launch wrote disk and synced") {
            disk.read(kept) != nil && disk.readAbout(kept)?.sessionId != nil
        }
        let persistedSessionId = try XCTUnwrap(disk.readAbout(kept)?.sessionId)
        XCTAssertEqual(disk.readAbout(kept)?.installId, installId)
        let seedSyncCount = await api.syncRequests.count
        XCTAssertGreaterThan(seedSyncCount, 0)
        seedDevice.end()

        // Make a new unsaid report directly in a restored session, persist THAT pre-taken disk,
        // then make the directory read-only so `session.taken`'s disk write fails.
        let preTakenSession = try PrimerMachineSession(plan: planBytes, views: viewsBytes)
        if let existing = disk.read(kept) {
            try preTakenSession.restore(existing)
        }
        _ = try preTakenSession.presence(here: false, now: nuxieMachineNow())
        try preTakenSession.say()
        let unsaidBefore = try preTakenSession.reportSaids()
        XCTAssertFalse(unsaidBefore.isEmpty)
        try disk.describe(kept, views: pub.views.sha256, sessionId: persistedSessionId, installId: installId)
        try disk.write(try preTakenSession.disk(), as: kept)

        // Lock the disk directory read-only inside the sync handler AFTER `say()` persisted the
        // numbered report state and enqueued the reports, right BEFORE `session.taken(through:)`
        // attempts to write the retired disk.
        let diskDirPath = diskDir.path
        await api.setOnSyncHook { request in
            if !request.items.isEmpty {
                try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: diskDirPath)
            }
        }
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diskDirPath)
        }

        let beforeFirstPostItems = await api.syncRequests.flatMap(\.items).count
        let failingWriteDevice = try PrimerDevice(
            kept: kept,
            plan: planBytes,
            views: viewsBytes,
            viewsSHA256: pub.views.sha256,
            transport: PrimerNoServer(),
            syncChannel: channel,
            deviceInstallId: installId,
            allowedDeviceDistinctIds: { ["anon-device-sync"] },
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: 1,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        failingWriteDevice.launch()
        try await waitAsync("first post synced unsaid report before post-taken write failed") {
            let count = await api.syncRequests.flatMap(\.items).count
            return count > beforeFirstPostItems
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        let syncedNumbersAfterFirst = Set(await api.syncRequests.flatMap(\.items).map(\.n))
        failingWriteDevice.end()
        await api.setOnSyncHook(nil)

        // Relaunch from the STILL-OLD unretired disk (simulating crash after failed disk write).
        // Because `nux_report_dedup` was NOT pruned while `fence.isHeld == false`, the already-
        // acknowledged report numbers must NOT be re-enqueued under new sync numbers!
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diskDir.path)
        let relaunchedDevice = try PrimerDevice(
            kept: kept,
            plan: planBytes,
            views: viewsBytes,
            viewsSHA256: pub.views.sha256,
            transport: PrimerNoServer(),
            syncChannel: channel,
            deviceInstallId: installId,
            allowedDeviceDistinctIds: { ["anon-device-sync"] },
            disk: disk,
            tracks: nil,
            refusal: PrimerRefusal(),
            askWait: 1,
            appHere: { true },
            worldNow: { (online: true, clear: true) }
        )
        let maxPreRelaunchN = syncedNumbersAfterFirst.max() ?? 0
        let preRelaunchSyncCount = await api.syncRequests.count
        relaunchedDevice.launch()
        try await waitAsync("relaunched device completed launch sync") {
            let count = await api.syncRequests.count
            return count > preRelaunchSyncCount
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        let postRelaunchItems = await api.syncRequests.dropFirst(preRelaunchSyncCount).flatMap(\.items)
        // None of the previously-enqueued report payloads from `unsaidBefore` may be re-enqueued
        // under a new sync item number > maxPreRelaunchN!
        let unsaidPayloads = Set(unsaidBefore.map(\.bytes))
        for item in postRelaunchItems where item.n > maxPreRelaunchN {
            if case .nux(_, _, _, let saidData) = item.payload {
                XCTAssertFalse(
                    unsaidPayloads.contains(saidData),
                    "previously acknowledged report must not be re-enqueued under new n=\(item.n) after failed disk write"
                )
            }
        }
        relaunchedDevice.end()
    }

    func testDismissEmitsAndSyncsSaidEndingAndReleasesHeldCopy() async throws {
        let api = MockDeviceApi()
        let (published, assetBase, publications) = try devicePublished(for: ["two-starts-first"])
        let pub = try XCTUnwrap(publications.first)
        await api.configure(
            published: published,
            assetBaseUrl: assetBase,
            answers: [
                pub.experienceId: SyncPlanAnswer(plan: pub.plan.sha256, answer: Vectors.answerCurrentHex)
            ]
        )

        let (coordinator, _) = try makeCoordinator(api: api)
        let installId = await coordinator.installState().installId
        let channel = DefaultPrimerSyncChannel(coordinator: coordinator)

        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = PrimerHost(presentingFrom: { presenting })
        host.personIs(1, distinctId: "anon-device-sync")
        await host.begin(PrimerExperienceServices(
            directory: directory,
            files: files,
            store: NoStore(),
            install: installId,
            tracks: NoTracks(),
            syncChannel: channel
        ))

        _ = try await coordinator.sync(open: true)
        try await waitAsync("launch synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.word, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        await host.offer(PrimerEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: 1))
        try await waitUntil("sheet is presented") {
            guard let sheet = presenting.presentedViewController else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil
        }
        try await waitAsync("start synced") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.start, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }

        await host.dismiss()
        try await waitUntil("sheet dismissed") { presenting.presentedViewController == nil }
        try await waitAsync("Said::Ending synced via /v1/sync") {
            let reqs = await api.syncRequests
            return reqs.contains { req in
                req.items.contains { item in
                    if case .nux(.ending, _, _, _) = item.payload { return true }
                    return false
                }
            }
        }
        let held = await host.collectHeldCopiesForTesting()
        XCTAssertTrue(held.copies.isEmpty, "dismiss() must release the dismissed copy from have")

        await host.end()
    }

    func testDurableServerCallPostSendConnectionLostStaysKeepOutWhilePreSendOfflineFailsFast() async throws {
        let source = """
        routes nav
          page "/"

        shape Booking
          id: string

        send server book(email: string): Booking

        event client opened()

        component Booker
          state booked_id = ""
          state failed_offline = false
          mutation booked: Booking  then confirmed

          on opened
            open

          action open
            nav = push(nav, path("page"))
            send booked = book(email="ana@example.com")

          action confirmed
            match booked
              case some(done)
                booked_id = done.id
              case none
                booked_id = ""

          task missed  when failed(booked) and here
            change(say_why)

          action say_why
            match failure(booked)
              case some(problem)
                failed_offline = problem.code == "offline"
              case none
                failed_offline = false

          view
            for e in stack(nav) key=e.id
              Page()  presentation="cover"

        component Page
          view
            column padding=24
              text "Booking"
        """

        // Part 1: Post-send `URLError(.networkConnectionLost)` on a durable `send server`
        // mutation must NEVER settle offline — it stays in `.keepOut` and settles on retry.
        do {
            let expId = "exp_booker_keepout"
            let planSHA = String(repeating: "a", count: 64)
            let viewsSHA = String(repeating: "b", count: 64)
            let api = MockDeviceApi()
            await api.configure(
                published: nil,
                assetBaseUrl: nil,
                answers: [
                    expId: SyncPlanAnswer(plan: planSHA, answer: Vectors.answerCurrentHex)
                ]
            )
            final class AttemptCounter: @unchecked Sendable {
                private let lock = NSLock()
                private var count = 0
                func next() -> Int {
                    lock.withLock {
                        count += 1
                        return count
                    }
                }
            }
            let counter = AttemptCounter()
            await api.setCallHandler { _ in
                let number = counter.next()
                if number == 1 {
                    throw URLError(.networkConnectionLost)
                }
                return SyncCallResponse(
                    now: Date(),
                    asked: Vectors.askedBookingReplyHex(id: "bk_888"),
                    statusCode: 200
                )
            }

            let (coordinator, _) = try makeCoordinator(api: api)
            let channel = DefaultPrimerSyncChannel(coordinator: coordinator)
            let kept = PrimerDisk.Kept(person: 1, experience: expId, plan: planSHA)
            let disk = PrimerDisk(directory: directory.appendingPathComponent("disk-keepout", isDirectory: true))
            let device = try PrimerDevice(
                kept: kept,
                viewsSHA256: viewsSHA,
                openSession: {
                    try PrimerMachineSession(
                        files: [("main.pr", source)],
                        assets: [],
                        root: "main",
                        app: "app",
                        experience: expId,
                        version: 1
                    )
                },
                transport: PrimerNoServer(),
                syncChannel: channel,
                allowedDeviceDistinctIds: { ["anon-device-sync"] },
                disk: disk,
                tracks: nil,
                refusal: PrimerRefusal(),
                askWait: 1,
                appHere: { true },
                worldNow: { (online: true, clear: true) }
            )
            device.launch()
            try await waitAsync("launch synced") {
                let reqs = await api.syncRequests
                return reqs.contains { req in
                    req.items.contains { item in
                        if case .nux(.word, _, _, _) = item.payload { return true }
                        return false
                    }
                }
            }

            let presenting = UIViewController()
            window = try sceneWindow(presenting)
            let presenter = PrimerMachineSheetPresenter(host: presenting) { _ in }
            await device.free(for: presenter)
            let compiled = try PrimerMachineSession(
                files: [("main.pr", source)],
                assets: [],
                root: "main",
                app: "app",
                experience: expId,
                version: 1
            )
            var capturedEdge: PrimerMachineEdge?
            await presenter.start(.event("opened", values: [])) { onReport in
                let edge = device.lend(to: presenter) { session in
                    PrimerMachineEdge(
                        session: session,
                        store: PrimerMachineStandInStore(),
                        bytes: EmptyByteSource(),
                        keepDisk: device.keepDisk(),
                        tracked: device.tracked(),
                        serverCall: device.postServerCall(),
                        onReport: onReport
                    )
                }
                capturedEdge = edge
                return (edge, compiled)
            }
            let edge = try XCTUnwrap(capturedEdge)

            // Wait for attempt 1 (`URLError.networkConnectionLost`) to run, then verify
            // the durable mutation did NOT settle offline and later succeeds on retry #2.
            try await waitAsync("retry #2 delivered Asked reply after post-send networkConnectionLost") {
                let calls = await api.callRequests
                if calls.count < 2 { return false }
                let bookedId = try? await edge.slot("booked_id")
                return bookedId == .text("bk_888")
            }
            let failedOffline = try await edge.slot("failed_offline")
            XCTAssertEqual(failedOffline, .bool(false), "post-send connection loss must keep durable mutation in keepOut, not settle offline")

            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }

        // Part 2: Pre-send offline (`worldNow().online == false`) fails fast cleanly
        // through `deliveryGate` without ever issuing a `/v1/call` request.
        do {
            let expId = "exp_booker_presend_offline"
            let planSHA = String(repeating: "c", count: 64)
            let viewsSHA = String(repeating: "d", count: 64)
            let api = MockDeviceApi()
            let (coordinator, _) = try makeCoordinator(api: api)
            let channel = DefaultPrimerSyncChannel(coordinator: coordinator)
            let kept = PrimerDisk.Kept(person: 1, experience: expId, plan: planSHA)
            let disk = PrimerDisk(directory: directory.appendingPathComponent("disk-offline", isDirectory: true))
            let device = try PrimerDevice(
                kept: kept,
                viewsSHA256: viewsSHA,
                openSession: {
                    try PrimerMachineSession(
                        files: [("main.pr", source)],
                        assets: [],
                        root: "main",
                        app: "app",
                        experience: expId,
                        version: 1
                    )
                },
                transport: PrimerNoServer(),
                syncChannel: channel,
                allowedDeviceDistinctIds: { ["anon-device-sync"] },
                disk: disk,
                tracks: nil,
                refusal: PrimerRefusal(),
                askWait: 1,
                appHere: { true },
                worldNow: { (online: false, clear: true) }
            )

            let presenting = UIViewController()
            window = try sceneWindow(presenting)
            let presenter = PrimerMachineSheetPresenter(host: presenting) { _ in }
            await device.free(for: presenter)
            let compiled = try PrimerMachineSession(
                files: [("main.pr", source)],
                assets: [],
                root: "main",
                app: "app",
                experience: expId,
                version: 1
            )
            var capturedEdge: PrimerMachineEdge?
            await presenter.start(.event("opened", values: [])) { onReport in
                let edge = device.lend(to: presenter) { session in
                    PrimerMachineEdge(
                        session: session,
                        store: PrimerMachineStandInStore(),
                        bytes: EmptyByteSource(),
                        keepDisk: device.keepDisk(),
                        tracked: device.tracked(),
                        serverCall: device.postServerCall(),
                        onReport: onReport
                    )
                }
                capturedEdge = edge
                return (edge, compiled)
            }
            let edge = try XCTUnwrap(capturedEdge)

            try await waitAsync("pre-send offline settled mutation cleanly") {
                (try? await edge.slot("failed_offline")) == .bool(true)
            }
            let callsSent = await api.callRequests
            XCTAssertTrue(callsSent.isEmpty, "pre-send offline must fail fast without posting /v1/call")

            presenter.end()
            device.recordOver(of: presenter)
            device.end()
        }
    }
}
#endif
