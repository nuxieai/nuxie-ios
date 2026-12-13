#if os(iOS) && !targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
@testable import Nuxie
import NuxieRuntime
@testable import PrimerMachine
import PrimerMachineTestSupport
import XCTest

/// Unit and edge tests for Plan v29 + Runtime R3 iOS SDK parity:
/// - `UNIV-7558`: `PrimerMachineEnvironment.locale`/`platform` and `open_link(url)`
/// - `UNIV-6488`: `startEntryClientReads` pre-start hold and `PrimerProductDiskCache`
/// - `UNIV-7193`: Rapid on-demand `source server` cancellation and offline fail-fast
/// - `HostFault::EngineDeadline` and bounded `purchase(...)` pending timeout
/// - Interactive Magic Move `moveScrub` / `moveRelease`
final class PlanV29ParityTests: XCTestCase {

    // MARK: - Helpers

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func withValue<R>(_ body: (inout Value) -> R) -> R {
            lock.withLock { body(&value) }
        }
    }

    private func captureRenderedSemantics(
        of player: NuxieNativeRuntime,
        size: CGSize = CGSize(width: 320, height: 480)
    ) async throws -> NuxieNativeSemanticCapture {
        try await player.setLayoutSize(width: Float(size.width), height: Float(size.height))
        _ = try await player.resize(pixelWidth: UInt32(2 * size.width), pixelHeight: UInt32(2 * size.height))
        let (_, semantics) = try await Pixels.render(
            player,
            width: Int(2 * size.width),
            height: Int(2 * size.height),
            scale: 2,
            capturesSemantics: true
        )
        return try XCTUnwrap(semantics, "rendered frame produced no semantic snapshot")
    }

    private struct EmptyBytes: PrimerMachineByteSource {
        func bytes(for path: String) async throws -> Data {
            throw NSError(domain: "EmptyBytes", code: 404, userInfo: [NSLocalizedDescriptionKey: path])
        }
    }

    private final class MockStore: PrimerStoreService, @unchecked Sendable {
        private let lock = NSLock()
        var products: [String: PrimerStoreProduct] = [:]
        var entitlements: [String: Bool] = [:]
        var productError: Error?
        var hasError: Error?
        var purchaseStatus: PrimerPurchaseStatus = .completed
        var hangProduct = false
        var hangPurchase = false
        private(set) var productCalls: [String] = []
        private(set) var hasCalls: [String] = []

        func product(id: String) async throws -> PrimerStoreProduct? {
            let (shouldHang, error, item) = lock.withLock { () -> (Bool, Error?, PrimerStoreProduct?) in
                productCalls.append(id)
                return (hangProduct, productError, products[id])
            }
            if shouldHang {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
            if let error { throw error }
            return item
        }

        func has(id: String) async throws -> Bool {
            let (error, owned) = lock.withLock { () -> (Error?, Bool) in
                hasCalls.append(id)
                return (hasError, entitlements[id] ?? products[id]?.owned ?? false)
            }
            if let error { throw error }
            return owned
        }

        func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            let (shouldHang, status) = lock.withLock { (hangPurchase, purchaseStatus) }
            if shouldHang {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
            return status
        }

        func restore(for person: UInt64) async -> PrimerPurchaseStatus {
            lock.withLock { purchaseStatus }
        }
    }

    private final class ManualSleepProvider: SleepProviderProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [(TimeInterval, CheckedContinuation<Void, any Error>)] = []
        private var onWait: (@Sendable () -> Void)?

        func sleep(for duration: TimeInterval) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let callback = lock.withLock { () -> (@Sendable () -> Void)? in
                        waiters.append((duration, continuation))
                        return onWait
                    }
                    callback?()
                }
            } onCancel: {
                let pending = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
                    let all = waiters.map(\.1)
                    waiters.removeAll()
                    return all
                }
                for waiter in pending {
                    waiter.resume(throwing: CancellationError())
                }
            }
        }

        var waiterCount: Int { lock.withLock { waiters.count } }

        func waitUntilParked(count: Int = 1) async {
            for _ in 0..<200 {
                if waiterCount >= count { return }
                await Task.yield()
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }

        func fireAll() {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
                let all = waiters.map(\.1)
                waiters.removeAll()
                return all
            }
            for waiter in pending {
                waiter.resume()
            }
        }
    }

    private static let samplePublication: PrimerPublication = try! JSONDecoder().decode(
        PrimerPublication.self,
        from: Data("""
            {
              "schema": "nuxie.nux-publication.v1",
              "experienceId": "exp_v29",
              "experienceVersionId": "ver_v29_1",
              "versionNumber": 1,
              "environment": "test",
              "appPlatformId": "app_ios",
              "buildId": "build_v29_1",
              "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
              "views": {"key": "views.bin", "sha256": "\(String(repeating: "b", count: 64))", "sizeBytes": 1},
              "assets": []
            }
            """.utf8)
    )

    private static let sampleProduct = PrimerStoreProduct(
        id: "com.example.pro.annual",
        title: "Pro Annual",
        price: "$49.99",
        period: "year",
        perMonth: "$4.17",
        owned: true,
        offer: PrimerStoreOffer(kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: true)
    )

    private func makeSession(source: String, experience: String = "v29") throws -> PrimerMachineSession {
        try PrimerMachineSession(
            files: [("main.pr", source)],
            assets: [],
            root: "main",
            app: "app",
            experience: experience,
            version: 1
        )
    }

    private static func makeTempCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("primer-product-cache-\(UUID().uuidString).json")
    }

    // MARK: - 1. UNIV-7558: Environment locale & platform

    func testEnvironmentLocaleAndPlatformReachV29Plan() async throws {
        let source = """
        routes nav
          home "/"

        event client started()

        component App
          on started
            begin

          action begin
            nav = push(nav, path("home"))

          view
            for e in stack(nav) key=e.id
              Home() presentation="cover"

        component Home
          view
            column
              text `loc=${env(locale)} plat=${env(platform)}` id="env_line"
        """
        let session = try makeSession(source: source, experience: "env_v29")
        let env = PrimerMachineEnvironment(dark: false, textSize: 17, locale: "ja_JP", platform: "ios")
        XCTAssertEqual(env.locale, "ja-JP")
        XCTAssertEqual(env.platform, "ios")

        let edge = PrimerMachineEdge(
            session: session,
            store: PrimerMachineStandInStore(),
            bytes: EmptyBytes(),
            onReport: { _ in }
        )
        await edge.environment(env, now: 100)
        await edge.start(event: "started", now: 200)
        let rawShown = await edge.shown
        let shown = try XCTUnwrap(rawShown)
        let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
        await edge.place(place, for: shown, now: 210)
        let rawPlayer = await edge.screen()
        let player = try XCTUnwrap(rawPlayer)
        try await player.setLayoutSize(width: 320, height: 480)
        _ = try await player.resize(pixelWidth: 640, pixelHeight: 960)
        let result = await edge.frame(elapsedSeconds: 0, now: 220)
        let snapshot = try await captureRenderedSemantics(of: player)
        let labels = snapshot.tree.nodes.map(\.label).joined(separator: " ")
        XCTAssertTrue(labels.contains("loc=ja-JP plat=ios"), "expected rendered env text, got: \(labels) (step: \(result))")
        try await edge.close()
    }

    // MARK: - 2. UNIV-7558: open_link(url) validation and opener dispatch

    func testValidatedLinkURLAcceptsSafeSchemesAndRejectsMalformedOrDangerous() {
        XCTAssertEqual(PrimerMachineEdge.validatedLinkURL(from: "https://nuxie.io/docs")?.absoluteString, "https://nuxie.io/docs")
        XCTAssertEqual(PrimerMachineEdge.validatedLinkURL(from: "http://example.com/path?q=1")?.absoluteString, "http://example.com/path?q=1")
        XCTAssertEqual(PrimerMachineEdge.validatedLinkURL(from: "myapp://paywall/offer")?.absoluteString, "myapp://paywall/offer")
        XCTAssertEqual(PrimerMachineEdge.validatedLinkURL(from: "mailto:support@nuxie.io")?.absoluteString, "mailto:support@nuxie.io")

        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: ""))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "   "))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "not a url"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "https://"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "javascript:alert(1)"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "data:text/html,<script>1</script>"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "file:///etc/passwd"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "myapp:"))
        XCTAssertNil(PrimerMachineEdge.validatedLinkURL(from: "myapp://"))
    }

    func testOpenLinkDispatchesValidURLAndRejectsInvalidURLWithoutCallingOpener() async throws {
        let source = """
        routes nav
          home "/"

        shape OpenLinkResult
          opened: boolean

        send client open_link(url: string): OpenLinkResult

        event client open_valid()
        event client open_invalid()
        event client open_refused()

        component App
          mutation link_op: OpenLinkResult

          on open_valid
            do_valid
          on open_invalid
            do_invalid
          on open_refused
            do_refused

          action do_valid
            nav = push(nav, path("home"))
            send link_op = open_link(url="https://nuxie.io/pricing")

          action do_invalid
            nav = push(nav, path("home"))
            send link_op = open_link(url="javascript:alert(1)")

          action do_refused
            nav = push(nav, path("home"))
            send link_op = open_link(url="myapp://unsupported")

          view
            for e in stack(nav) key=e.id
              Home() presentation="cover"

        component Home
          view
            text "Home"
        """

        // Valid URL opens via injected opener and settles cleanly.
        do {
            let openedURLs = Locked<[URL]>([])
            let session = try makeSession(source: source, experience: "open_link_valid")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                openLink: { url in
                    openedURLs.withValue { $0.append(url) }
                    return true
                },
                onReport: { _ in }
            )
            await edge.start(event: "open_valid", now: 1_000)
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)
            XCTAssertEqual(openedURLs.withValue { $0.map(\.absoluteString) }, ["https://nuxie.io/pricing"])
            let fault = await edge.fault
            XCTAssertNil(fault)
            let replies = await edge.log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            XCTAssertEqual(replies, [.answer([.bool(true)])])
            try await edge.close()
        }

        // Invalid / dangerous URL never invokes the opener and settles as refused.
        do {
            let openerCalled = Locked(false)
            let session = try makeSession(source: source, experience: "open_link_invalid")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                openLink: { _ in
                    openerCalled.withValue { $0 = true }
                    return true
                },
                onReport: { _ in }
            )
            await edge.start(event: "open_invalid", now: 1_000)
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)
            XCTAssertFalse(openerCalled.withValue { $0 })
            let fault = await edge.fault
            XCTAssertNil(fault)
            let replies = await edge.log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            guard case .failure(let failure)? = replies.first else {
                return XCTFail("expected refused failure reply, got \(replies)")
            }
            XCTAssertEqual(failure.code, .refused)
            XCTAssertEqual(failure.reason, "invalid-url")
            try await edge.close()
        }

        // Opener returning false settles cleanly with open-link-failed refusal.
        do {
            let session = try makeSession(source: source, experience: "open_link_refused")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                openLink: { _ in false },
                onReport: { _ in }
            )
            await edge.start(event: "open_refused", now: 1_000)
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)
            let fault = await edge.fault
            XCTAssertNil(fault)
            let replies = await edge.log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            guard case .failure(let failure)? = replies.first else {
                return XCTFail("expected refused failure reply, got \(replies)")
            }
            XCTAssertEqual(failure.code, .refused)
            XCTAssertEqual(failure.reason, "open-link-failed")
            try await edge.close()
        }
    }

    // MARK: - 3. UNIV-6488: startEntryClientReads hold & PrimerProductDiskCache

    func testStartEntryClientReadsExposesWaitReadsAndHoldsUntilSettledOrTimedOut() async throws {
        let source = """
        use product from "nuxie/store"

        routes nav
          home "/"

        event client started()

        component App
          resource annual = product(ios="com.example.pro.annual")

          on started
            begin

          action begin
            if annual.owned or not annual.owned
              nav = push(nav, path("home"))

          view
            for e in stack(nav) key=e.id
              Home() presentation="cover"

        component Home
          view
            text "Ready"
        """
        let session = try makeSession(source: source, experience: "wait_reads_test")
        let readIds = try session.startEntryClientReads(at: 0)
        XCTAssertEqual(readIds.count, 1, "expected one client wait_read for `annual`")
        let byEvent = try session.startEntryClientReads(for: "started")
        XCTAssertEqual(byEvent, readIds)
        XCTAssertThrowsError(try session.startEntryClientReads(at: 99)) { error in
            XCTAssertEqual(error as? PrimerMachineError, .outOfRange)
        }

        // Case A: Pre-start hold waits for prepareClientReads to settle before starting.
        do {
            struct HoldState {
                var receivedReadIds: [UInt32] = []
                var releaseHold: CheckedContinuation<Void, Never>?
            }
            let hold = Locked(HoldState())
            let sessionA = try makeSession(source: source, experience: "wait_reads_settle")
            let edge = PrimerMachineEdge(
                session: sessionA,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                prepareClientReads: { ids in
                    await withCheckedContinuation { continuation in
                        hold.withValue {
                            $0.receivedReadIds = ids
                            $0.releaseHold = continuation
                        }
                    }
                },
                clientReadHoldTimeout: 5.0,
                onReport: { _ in }
            )
            let startTask = Task {
                await edge.start(event: "started", now: 1_000)
            }
            for _ in 0..<200 {
                if hold.withValue({ $0.releaseHold != nil }) { break }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            XCTAssertEqual(hold.withValue { $0.receivedReadIds }, readIds)
            // Entry has not started yet while held.
            let shownWhileHeld = await edge.shown
            XCTAssertNil(shownWhileHeld)
            hold.withValue { state -> CheckedContinuation<Void, Never>? in
                let cont = state.releaseHold
                state.releaseHold = nil
                return cont
            }?.resume()
            await startTask.value
            let shownAfterRelease = await edge.shown
            XCTAssertNotNil(shownAfterRelease)
            try await edge.close()
        }

        // Case B: Hung pre-start hold is bounded by clientReadHoldTimeout so slow/offline StoreKit never hangs.
        do {
            let clock = ManualSleepProvider()
            let sessionB = try makeSession(source: source, experience: "wait_reads_timeout")
            let edge = PrimerMachineEdge(
                session: sessionB,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                prepareClientReads: { _ in
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                },
                clientReadHoldTimeout: 2.5,
                sleep: { try await clock.sleep(for: $0) },
                onReport: { _ in }
            )
            let startTask = Task {
                await edge.start(event: "started", now: 1_000)
            }
            await clock.waitUntilParked()
            clock.fireAll()
            await startTask.value
            let shownAfterTimeout = await edge.shown
            XCTAssertNotNil(shownAfterTimeout, "start must proceed once the pre-start hold timeout fires")
            try await edge.close()
        }
    }

    func testProductDiskCachePersistsFallsBackOfflineAndClearsEntitlementsOnReset() async throws {
        let cacheURL = Self.makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let service = MockStore()
        service.products[Self.sampleProduct.id] = Self.sampleProduct
        service.entitlements["pro"] = true

        let cache1 = PrimerProductDiskCache(fileURL: cacheURL)
        let store1 = PrimerStore(
            service: service,
            person: 1,
            publication: Self.samplePublication,
            cache: cache1
        )

        // 1. Live product + has calls populate the disk cache.
        let productCall = PrimerMachineCall(
            id: PrimerMachineCallID(record: 1, generation: 1, counter: 1),
            externName: "product",
            awaited: true,
            place: .client,
            arguments: [PrimerMachineField(name: "ios", value: .text(Self.sampleProduct.id))]
        )
        let hasCall = PrimerMachineCall(
            id: PrimerMachineCallID(record: 1, generation: 1, counter: 2),
            externName: "has",
            awaited: true,
            place: .client,
            arguments: [PrimerMachineField(name: "entitlement", value: .text("pro"))]
        )
        let liveProductReply = try await store1.perform(productCall).value
        XCTAssertEqual(liveProductReply, PrimerStore.reply(Self.sampleProduct))
        let liveHasReply = try await store1.perform(hasCall).value
        XCTAssertEqual(liveHasReply, .answer([.bool(true)]))

        // 2. Reload from disk into a fresh cache instance and simulate offline StoreKit.
        let cache2 = PrimerProductDiskCache(fileURL: cacheURL)
        let offlineService = MockStore()
        offlineService.productError = PrimerStoreFailure.offline
        offlineService.hasError = PrimerStoreFailure.offline
        let offlineStore = PrimerStore(
            service: offlineService,
            person: 1,
            publication: Self.samplePublication,
            cache: cache2
        )
        let cachedProductReply = try await offlineStore.perform(productCall).value
        XCTAssertEqual(cachedProductReply, PrimerStore.reply(Self.sampleProduct))
        let cachedHasReply = try await offlineStore.perform(hasCall).value
        XCTAssertEqual(cachedHasReply, .answer([.bool(true)]))

        // 3. Timed-out StoreKit also falls back to disk-cached values.
        let clock = ManualSleepProvider()
        let hungService = MockStore()
        hungService.hangProduct = true
        let timeoutStore = PrimerStore(
            service: hungService,
            person: 1,
            publication: Self.samplePublication,
            sleepProvider: clock,
            cache: cache2,
            productReadTimeout: 2.0
        )
        let task = timeoutStore.perform(productCall)
        await clock.waitUntilParked()
        clock.fireAll()
        let fallbackReply = try await task.value
        XCTAssertEqual(fallbackReply, PrimerStore.reply(Self.sampleProduct))

        // 4. Sign-out / reset clears ownership/entitlement cache on disk and resets `owned = false`.
        cache2.clearEntitlements()
        let cache3 = PrimerProductDiskCache(fileURL: cacheURL)
        XCTAssertNil(cache3.has(entitlement: "pro"))
        XCTAssertNil(cache3.has(entitlement: Self.sampleProduct.id))
        let postResetProduct = try XCTUnwrap(cache3.product(for: Self.sampleProduct.id))
        XCTAssertEqual(postResetProduct.price, "$49.99")
        XCTAssertFalse(postResetProduct.owned, "clearEntitlements must wipe cached ownership on sign-out/reset")
    }

    // MARK: - 4. UNIV-7193: Rapid source server cancellation & offline fail-fast

    func testRapidSourceServerReadCancelsSupersededTaskAndOfflineFailsFast() async throws {
        let source = """
        routes nav
          main "/"

        event client started()

        shape Lookup
          found: boolean

        source server check_code(code: string): Lookup

        component App
          state code = "ALPHA"
          resource result: Lookup = check_code(code=code)

          on started
            begin

          action begin
            nav = push(nav, path("main"))

          action change_code
            code = "BETA"

          view
            for e in stack(nav) key=e.id
              Main(change_code=change_code) presentation="cover"

        component Main
          props
            change_code: action

          view
            column
              button id="swap" press=change_code
                text "Swap"
        """

        // Case A: Changing `code` cancels the first in-flight server task immediately.
        do {
            struct CancelState {
                var firstCancelled = false
                var callCount = 0
                var firstStartedContinuation: CheckedContinuation<Void, Never>?
                var firstStarted = false
            }
            let state = Locked(CancelState())

            // Conversation v5 Asked::Reply(Value([Bool(true)]))
            let askedTrue = Data([0x50, 0x52, 0x4d, 0x43, 0x05, 0x05, 0x00, 0x01, 0x01,
                                  0x01, 0x00, 0x00, 0x00, 0x01, 0x01])

            let session = try makeSession(source: source, experience: "source_server_cancel")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                serverCall: { _, _ in
                    let number = state.withValue { s -> Int in
                        s.callCount += 1
                        return s.callCount
                    }
                    if number == 1 {
                        let cont = state.withValue { s -> CheckedContinuation<Void, Never>? in
                            s.firstStarted = true
                            let c = s.firstStartedContinuation
                            s.firstStartedContinuation = nil
                            return c
                        }
                        cont?.resume()
                        return await withTaskCancellationHandler {
                            try? await Task.sleep(nanoseconds: 60_000_000_000)
                            return .keepOut
                        } onCancel: {
                            state.withValue { $0.firstCancelled = true }
                        }
                    }
                    return .answer(askedTrue)
                },
                onReport: { _ in }
            )
            await edge.world(.online(true), now: 500)
            await edge.start(event: "started", now: 1_000)
            let rawShown = await edge.shown
            let shown = try XCTUnwrap(rawShown)
            let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
            await edge.place(place, for: shown, now: 1_010)
            let rawPlayer = await edge.screen()
            let player = try XCTUnwrap(rawPlayer)
            try await player.setLayoutSize(width: 320, height: 480)
            _ = try await player.resize(pixelWidth: 640, pixelHeight: 960)
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)

            if !state.withValue({ $0.firstStarted }) {
                await withCheckedContinuation { continuation in
                    let immediate = state.withValue { s -> Bool in
                        if s.firstStarted { return true }
                        s.firstStartedContinuation = continuation
                        return false
                    }
                    if immediate { continuation.resume() }
                }
            }
            let inFlightBefore = await edge.serverCallsInFlight
            XCTAssertEqual(inFlightBefore, 1)

            // Tap "Swap" to change `code` from "ALPHA" -> "BETA", superseding read #1.
            let snapshot = try await captureRenderedSemantics(of: player)
            let swapNode = try XCTUnwrap(snapshot.tree.nodes.first { $0.label.contains("Swap") })
            _ = await edge.frame(
                semanticTaps: [PrimerMachineSemanticTap(captureID: snapshot.id, nodeID: swapNode.id)],
                on: shown,
                elapsedSeconds: 1.0 / 60.0,
                now: 1_032
            )
            for _ in 0..<100 {
                if state.withValue({ $0.firstCancelled }) { break }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertTrue(state.withValue { $0.firstCancelled }, "superseded source server read task must be cancelled immediately")
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 1_048)
            XCTAssertEqual(state.withValue { $0.callCount }, 2)
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        }

        // Case B: Offline device fails fast immediately without calling serverCall.
        do {
            let serverCalled = Locked(false)
            let session = try makeSession(source: source, experience: "source_server_offline")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                serverCall: { _, _ in
                    serverCalled.withValue { $0 = true }
                    return .keepOut
                },
                onReport: { _ in }
            )
            await edge.world(.online(false), now: 500)
            await edge.start(event: "started", now: 1_000)
            await edge.storeAnswered()
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)
            XCTAssertFalse(serverCalled.withValue { $0 }, "offline device must fail fast without invoking serverCall")
            let replies = await edge.log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            XCTAssertEqual(replies, [.failure(PrimerMachineEdge.offline)])
            try await edge.close()
        }

        // Case C: PrimerDevice.isOfflineNetworkError identifies offline/unreachable errors.
        XCTAssertTrue(PrimerDevice.isOfflineNetworkError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(PrimerDevice.isOfflineNetworkError(URLError(.networkConnectionLost)))
        XCTAssertTrue(PrimerDevice.isOfflineNetworkError(URLError(.cannotConnectToHost)))
        XCTAssertTrue(PrimerDevice.isOfflineNetworkError(NuxieSyncApiError.transportError("The Internet connection appears to be offline.")))
        XCTAssertFalse(PrimerDevice.isOfflineNetworkError(NuxieSyncApiError.timeout))
    }

    // MARK: - 5. HostFault::EngineDeadline & purchase pending timeout

    func testEngineDeadlineFaultEndsSessionAndEdgeCleanly() async throws {
        let source = """
        routes nav
          home "/"

        event client started()

        component App
          on started
            begin

          action begin
            nav = push(nav, path("home"))

          view
            for e in stack(nav) key=e.id
              Home() presentation="cover"

        component Home
          view
            text "Hello"
        """

        // Session-level check: hostFault(.engineDeadline) emits dismiss + end with "engine.deadline".
        do {
            let session = try makeSession(source: source, experience: "engine_deadline_session")
            _ = try session.start(event: "started", now: 1_000)
            let rows = try session.hostFault(.engineDeadline)
            XCTAssertEqual(rows.count, 2)
            guard case .end(.fault, let code) = rows.last else {
                return XCTFail("expected fault end row, got \(rows)")
            }
            XCTAssertEqual(code, "engine.deadline")
        }

        // Edge-level check: hostFault(.engineDeadline) works on an already-open player.
        do {
            let session = try makeSession(source: source, experience: "engine_deadline_edge")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                onReport: { _ in }
            )
            await edge.start(event: "started", now: 1_000)
            let rawShown = await edge.shown
            let shown = try XCTUnwrap(rawShown)
            let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
            await edge.place(place, for: shown, now: 1_010)
            _ = await edge.frame(elapsedSeconds: 0, now: 1_016)
            await edge.hostFault(.engineDeadline, now: 1_500)
            let fault = await edge.fault
            XCTAssertEqual(fault?.code, "engine.deadline")
            try await edge.close()
        }

        // Edge-level deadline guard check: hung player step triggers engine.deadline automatically.
        do {
            let clock = ManualSleepProvider()
            let session = try makeSession(source: source, experience: "engine_deadline_guard")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                engineStepDeadline: 1.0,
                sleep: { try await clock.sleep(for: $0) },
                deliverPress: { try session.scenePress($0, on: $1, now: $2) },
                stepDriver: { _, _, _, _, _ in
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    throw CancellationError()
                },
                onReport: { _ in }
            )
            await edge.start(event: "started", now: 1_000)
            let rawShown = await edge.shown
            let shown = try XCTUnwrap(rawShown)
            let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
            await edge.place(place, for: shown, now: 1_010)
            let frameTask = Task {
                await edge.frame(elapsedSeconds: 0, now: 1_016)
            }
            await clock.waitUntilParked()
            clock.fireAll()
            _ = await frameTask.value
            let fault = await edge.fault
            XCTAssertEqual(fault?.code, "engine.deadline")
            try await edge.close()
        }
    }

    func testPurchasePendingTimeoutSettlesCleanlyAsPending() async throws {
        let clock = ManualSleepProvider()
        let service = MockStore()
        service.hangPurchase = true
        let store = PrimerStore(
            service: service,
            person: 42,
            publication: Self.samplePublication,
            sleepProvider: clock,
            purchaseTimeout: 15.0
        )
        let purchaseCall = PrimerMachineCall(
            id: PrimerMachineCallID(record: 1, generation: 1, counter: 1),
            externName: "purchase",
            awaited: true,
            place: .client,
            arguments: [
                PrimerMachineField(
                    name: "product",
                    value: .shape([PrimerMachineField(name: "id", value: .text("com.example.pro.annual"))])
                )
            ]
        )
        let task = store.perform(purchaseCall)
        await clock.waitUntilParked()
        clock.fireAll()
        let reply = try await task.value
        XCTAssertEqual(reply, .purchase(.pending))
    }

    // MARK: - 6. Interactive Magic Move scrub & release bridge

    func testMoveScrubAndReleaseBridgeCommitCancelAndRejectNonFinite() async throws {
        let source = """
        routes nav
          first "/"
          second "/second"

        event client started()

        component App
          state landed = 0

          on started
            open

          action open
            nav = push(nav, path("first"))

          action go_second
            nav = push(nav, path("second"))

          action on_landed
            landed = landed + 1

          view
            for e in stack(nav) key=e.id
              if e.name == "first"
                First(go=go_second) presentation="cover"
              if e.name == "second"
                Second() presentation="move" moveend=on_landed

        component First
          props
            go: action
          view
            column
              box id="hero" width=80 height=80 background-color=#2255dd
              button id="go" press=go
                text "Go"

        component Second
          view
            column
              box id="hero" width=160 height=160 background-color=#2255dd
              text "Second"
        """

        // Commit path + non-finite validation
        do {
            let session = try makeSession(source: source, experience: "move_scrub_commit")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                onReport: { _ in }
            )
            await edge.start(event: "started", now: 100)
            let rawFirst = await edge.shown
            let first = try XCTUnwrap(rawFirst)
            let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
            await edge.place(place, for: first, now: 110)
            let rawPlayer = await edge.screen()
            let player = try XCTUnwrap(rawPlayer)
            try await player.setLayoutSize(width: 320, height: 480)
            _ = try await player.resize(pixelWidth: 640, pixelHeight: 960)
            _ = await edge.frame(elapsedSeconds: 0, now: 120)

            let snapshot = try await captureRenderedSemantics(of: player)
            let goNode = try XCTUnwrap(snapshot.tree.nodes.first { $0.label.contains("Go") })
            _ = await edge.frame(
                semanticTaps: [PrimerMachineSemanticTap(captureID: snapshot.id, nodeID: goNode.id)],
                on: first,
                elapsedSeconds: 1.0 / 60.0,
                now: 200
            )
            let stack = await edge.stack
            let second = try XCTUnwrap(stack.last?.shown)
            XCTAssertNotEqual(second, first)

            // Non-finite values are refused cleanly at the session layer.
            let invalidScrub = try await edge.server(now: 210) { s -> (Bool, [PrimerMachineRow]) in
                do {
                    try s.moveScrub(journey: second.journey, instance: second.instance, progress: .nan)
                    return (false, [])
                } catch PrimerMachineError.replyDoesNotFit {
                    return (true, [])
                }
            }
            XCTAssertTrue(invalidScrub)
            let invalidRelease = try await edge.server(now: 215) { s -> (Bool, [PrimerMachineRow]) in
                do {
                    try s.moveRelease(journey: second.journey, instance: second.instance, commit: true, velocity: .infinity)
                    return (false, [])
                } catch PrimerMachineError.replyDoesNotFit {
                    return (true, [])
                }
            }
            XCTAssertTrue(invalidRelease)

            // Scrub interactively to 0.5 and hold across wall time.
            let scrubbed = await edge.moveScrub(journey: second.journey, instance: second.instance, progress: 0.5, now: 220)
            XCTAssertTrue(scrubbed)
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 5_000)

            // Release with commit = true and settle.
            let released = await edge.moveRelease(journey: second.journey, instance: second.instance, commit: true, velocity: 1.0, now: 5_020)
            XCTAssertTrue(released)
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 6_500)
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        }

        // Cancel path: scrub to 0.4 then release(commit: false).
        do {
            let session = try makeSession(source: source, experience: "move_scrub_cancel")
            let edge = PrimerMachineEdge(
                session: session,
                store: PrimerMachineStandInStore(),
                bytes: EmptyBytes(),
                onReport: { _ in }
            )
            await edge.start(event: "started", now: 100)
            let rawFirst = await edge.shown
            let first = try XCTUnwrap(rawFirst)
            let place = PrimerMachineScreenPlace(top: 0, right: 0, bottom: 0, left: 0, width: 320, height: 480)
            await edge.place(place, for: first, now: 110)
            let rawPlayer = await edge.screen()
            let player = try XCTUnwrap(rawPlayer)
            try await player.setLayoutSize(width: 320, height: 480)
            _ = try await player.resize(pixelWidth: 640, pixelHeight: 960)
            _ = await edge.frame(elapsedSeconds: 0, now: 120)

            let snapshot = try await captureRenderedSemantics(of: player)
            let goNode = try XCTUnwrap(snapshot.tree.nodes.first { $0.label.contains("Go") })
            _ = await edge.frame(
                semanticTaps: [PrimerMachineSemanticTap(captureID: snapshot.id, nodeID: goNode.id)],
                on: first,
                elapsedSeconds: 1.0 / 60.0,
                now: 200
            )
            let stack = await edge.stack
            let second = try XCTUnwrap(stack.last?.shown)

            let scrubbed = await edge.moveScrub(journey: second.journey, instance: second.instance, progress: 0.4, now: 220)
            XCTAssertTrue(scrubbed)
            let released = await edge.moveRelease(journey: second.journey, instance: second.instance, commit: false, velocity: 1.0, now: 250)
            XCTAssertTrue(released)
            _ = await edge.frame(elapsedSeconds: 1.0 / 60.0, now: 2_000)
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        }
    }
}
#endif
