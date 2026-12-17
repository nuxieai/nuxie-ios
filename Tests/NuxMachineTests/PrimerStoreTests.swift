#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import NuxMachine
import NuxMachineTestSupport
import XCTest

/// `nux/store`'s calls reach the app's store by what their arguments name,
/// and its answers come back in `Product`'s field order. The oracle is the
/// fake store's own record of what it was asked and what it holds.
final class PrimerStoreTests: XCTestCase {
    private actor FakeStore: PrimerStoreService {
        var products: [String: PrimerStoreProduct] = [:]
        var productError: Error?
        var purchaseStatus: PrimerPurchaseStatus = .completed
        var breakoutPurchaseStatus: PrimerPurchaseStatus = .completed
        nonisolated let prefersWebBreakout: Bool
        private(set) var asked: [String] = []

        init(
            products: [PrimerStoreProduct] = [],
            productError: Error? = nil,
            purchaseStatus: PrimerPurchaseStatus = .completed,
            breakoutPurchaseStatus: PrimerPurchaseStatus = .completed,
            prefersWebBreakout: Bool = false
        ) {
            self.products = Dictionary(uniqueKeysWithValues: products.map { ($0.id, $0) })
            self.productError = productError
            self.purchaseStatus = purchaseStatus
            self.breakoutPurchaseStatus = breakoutPurchaseStatus
            self.prefersWebBreakout = prefersWebBreakout
        }

        func product(id: String) async throws -> PrimerStoreProduct? {
            asked.append("product \(id)")
            if let productError { throw productError }
            return products[id]
        }

        func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            asked.append("purchase \(id) for \(person) from \(publication.experienceVersionId)")
            return purchaseStatus
        }

        func purchaseViaWebBreakout(webProductId: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus {
            asked.append("breakout \(webProductId) for \(person) from \(publication.experienceVersionId)")
            return breakoutPurchaseStatus
        }

        func restore(for person: UInt64) async -> PrimerPurchaseStatus {
            asked.append("restore for \(person)")
            return purchaseStatus
        }
    }

    /// The person the store's record runs for.
    private static let her: UInt64 = 0x5eed

    /// The version the store's record runs.
    private static let version = try! JSONDecoder().decode(PrimerPublication.self, from: Data("""
        {"schema": "nuxie.nux-publication.v1", "experienceId": "exp_paywall", "experienceVersionId": "ver_paywall_3",
         "versionNumber": 3, "environment": "test", "appPlatformId": "app_ios", "buildId": "build_3",
         "plan": {"key": "plan.bin", "sha256": "\(String(repeating: "a", count: 64))", "sizeBytes": 1},
         "assets": []}
        """.utf8))

    private static let yearly = PrimerStoreProduct(
        id: "com.example.pro.yearly", title: "Pro Yearly", price: "$59.99", period: "year",
        perMonth: "$4.99", owned: false,
        offer: PrimerStoreOffer(kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: true))
    private static let lifetime = PrimerStoreProduct(
        id: "com.example.pro.lifetime", title: "Pro Lifetime", price: "$149.99", period: "",
        perMonth: nil, owned: true, offer: nil)

    private static func call(_ extern: String, _ arguments: [NuxMachineField] = []) -> NuxMachineCall {
        NuxMachineCall(id: NuxMachineCallID(record: 1, generation: 1, counter: 1),
                         externName: extern, awaited: true, place: .client, arguments: arguments)
    }

    func testProductAnswersTheProductItsIosArgumentNamesInProductOrder() async throws {
        let store = FakeStore(products: [Self.yearly, Self.lifetime])
        let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxMachineField(name: "android", value: .text("pro_yearly")),
        ])).value
        XCTAssertEqual(reply, .answer([
            .text("com.example.pro.yearly"), .text("Pro Yearly"), .text("$59.99"), .text("year"),
            .text("$4.99"), .bool(false),
            .enumeration("free_trial"), .text("$0.00"), .text("week"), .number(1), .number(1), .bool(true),
        ]))
        let asked = await store.asked
        XCTAssertEqual(asked, ["product com.example.pro.yearly"])
    }

    func testAnOptionalWithNothingInItIsNone() async throws {
        let store = FakeStore(products: [Self.lifetime])
        let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.lifetime")),
        ])).value
        XCTAssertEqual(reply, .answer([
            .text("com.example.pro.lifetime"), .text("Pro Lifetime"), .text("$149.99"), .text(""),
            .nothing, .bool(true),
            .nothing, .nothing, .nothing, .nothing, .nothing, .nothing,
        ]))
    }

    func testAProductTheStoreDoesNotHaveIsRefused() async throws {
        let reply = try await PrimerStore(service: FakeStore(), person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.missing")),
        ])).value
        guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
        XCTAssertEqual(failure.code, .refused)
        XCTAssertEqual(failure.reason, "no-product")
    }

    func testNoIosArgumentIsRefusedWithoutAskingTheStore() async throws {
        let store = FakeStore(products: [Self.yearly])
        let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
            NuxMachineField(name: "android", value: .text("pro_yearly")),
        ])).value
        guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
        XCTAssertEqual(failure.code, .refused)
        let asked = await store.asked
        XCTAssertEqual(asked, [])
    }

    func testNoConnectionIsOfflineRunningOutOfTimeIsTimeoutAndAnythingElseIsError() async throws {
        let cases: [(any Error, NuxMachineFailureCode)] = [
            (PrimerStoreFailure.offline, .offline), (PrimerStoreFailure.timeout, .timeout),
            (PrimerStoreFailure.other("the store is closed"), .error), (CocoaError(.fileReadUnknown), .error),
        ]
        for (thrown, expected) in cases {
            let store = FakeStore(productError: thrown)
            let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("product", [
                NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            ])).value
            guard case .failure(let failure) = reply else { return XCTFail("answered \(reply)") }
            XCTAssertEqual(failure.code, expected)
        }
    }

    func testPurchaseBuysTheIdOfTheProductItIsHandedForItsRecordsPersonFromItsVersion() async throws {
        let store = FakeStore(purchaseStatus: .cancelled)
        let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: .shape([
                NuxMachineField(name: "id", value: .text("com.example.pro.yearly")),
                NuxMachineField(name: "title", value: .text("Pro Yearly")),
            ])),
        ])).value
        XCTAssertEqual(reply, NuxMachineReply.purchase(.cancelled))
        let asked = await store.asked
        XCTAssertEqual(asked, ["purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3"])
    }

    func testRestoreIsForItsRecordsPersonAndAnswersTheStoresStatus() async throws {
        let store = FakeStore(purchaseStatus: .pending)
        let reply = try await PrimerStore(service: store, person: Self.her, publication: Self.version).perform(Self.call("restore")).value
        XCTAssertEqual(reply, NuxMachineReply.purchase(.pending))
        let asked = await store.asked
        XCTAssertEqual(asked, ["restore for \(Self.her)"])
    }

    func testAnyOtherExternIsAFault() async {
        do {
            _ = try await PrimerStore(service: FakeStore(), person: Self.her, publication: Self.version).perform(Self.call("refund")).value
            XCTFail("an unknown extern was answered")
        } catch {
            XCTAssertEqual(error as? NuxMachineStoreFault, .unknownExtern("refund"))
        }
    }

    // MARK: Product reply fields (UNIV-7991)

    /// Plan reading every offer field of `nux/store`'s twelve-field
    /// `Product` shape into slots so the machine itself validates the reply
    /// layout and values.
    private static func offerReadingPlan() -> NuxMachinePlanSource {
        let main = """
        use product from "nux/store"

        routes nav
          card "/"

        event client opened()

        component OfferCheck
          resource plan = product(ios="com.example.pro", android="pro")

          state asked = false
          state decided = false
          state has_offer = false
          state offer_kind = ""
          state offer_price = ""
          state offer_period = ""
          state offer_units = 0
          state offer_periods = 0
          state has_eligible = false
          state eligible = false

          on opened
            ask

          action ask
            asked = true

          task begin  when asked and not pending(plan) and here
            change(read_plan)

          action read_plan
            asked = false
            decided = true
            has_offer = plan.offer != none
            match plan.offer
              case some(kind)
                if kind == "free_trial"
                  offer_kind = "free_trial"
                else if kind == "pay_as_you_go"
                  offer_kind = "pay_as_you_go"
                else if kind == "pay_up_front"
                  offer_kind = "pay_up_front"
              case none
                offer_kind = ""
            offer_price = match plan.offer_price { case some(value) => value, case none => "" }
            offer_period = match plan.offer_period { case some(value) => value, case none => "" }
            offer_units = match plan.offer_units { case some(value) => value, case none => 0 }
            offer_periods = match plan.offer_periods { case some(value) => value, case none => 0 }
            has_eligible = plan.offer_eligible != none
            eligible = plan.offer_eligible == some(true)
            nav = push(nav, path("card"))

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Card(price=plan.price, close=close)  presentation="cover"

        component Card
          props
            price: string
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text price color=#eef3f1 font-size=16 id="price"
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return NuxMachinePlanSource(
            files: [NuxMachineSourceFile(path: "main.pr", text: main + "\n")],
            assets: [], root: "main", app: "app", experience: "offers", version: 1)
    }

    /// Every introductory-offer shape (no offer, free trial, pay-as-you-go,
    /// pay-up-front, and eligibility false) hands in the exact twelve fields
    /// of `Product` in `store.pr`'s order and is accepted by the machine with
    /// every slot matching.
    func testProductReplyCarriesTwelveFieldsAndMachineAcceptsEveryOfferCase() async throws {
        XCTAssertEqual(
            PrimerStore.ProductField.allCases.map(\.rawValue),
            ["id", "title", "price", "period", "per_month", "owned",
             "offer", "offer_price", "offer_period", "offer_units", "offer_periods", "offer_eligible"]
        )

        struct Case {
            let name: String
            let offer: PrimerStoreOffer?
            let expectedTail: [NuxMachineValue]
            let expectedKind: String
            let expectedPrice: String
            let expectedPeriod: String
            let expectedUnits: Double
            let expectedPeriods: Double
            let expectedHasEligible: Bool
            let expectedEligible: Bool
        }

        let cases: [Case] = [
            Case(
                name: "no offer",
                offer: nil,
                expectedTail: [.nothing, .nothing, .nothing, .nothing, .nothing, .nothing],
                expectedKind: "", expectedPrice: "", expectedPeriod: "",
                expectedUnits: 0, expectedPeriods: 0, expectedHasEligible: false, expectedEligible: false
            ),
            Case(
                name: "free trial",
                offer: PrimerStoreOffer(kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: true),
                expectedTail: [.enumeration("free_trial"), .text("$0.00"), .text("week"), .number(1), .number(1), .bool(true)],
                expectedKind: "free_trial", expectedPrice: "$0.00", expectedPeriod: "week",
                expectedUnits: 1, expectedPeriods: 1, expectedHasEligible: true, expectedEligible: true
            ),
            Case(
                name: "pay as you go",
                offer: PrimerStoreOffer(kind: .payAsYouGo, price: "$0.99", period: "month", units: 1, periods: 3, eligible: true),
                expectedTail: [.enumeration("pay_as_you_go"), .text("$0.99"), .text("month"), .number(1), .number(3), .bool(true)],
                expectedKind: "pay_as_you_go", expectedPrice: "$0.99", expectedPeriod: "month",
                expectedUnits: 1, expectedPeriods: 3, expectedHasEligible: true, expectedEligible: true
            ),
            Case(
                name: "pay up front",
                offer: PrimerStoreOffer(kind: .payUpFront, price: "$9.99", period: "month", units: 6, periods: 1, eligible: true),
                expectedTail: [.enumeration("pay_up_front"), .text("$9.99"), .text("month"), .number(6), .number(1), .bool(true)],
                expectedKind: "pay_up_front", expectedPrice: "$9.99", expectedPeriod: "month",
                expectedUnits: 6, expectedPeriods: 1, expectedHasEligible: true, expectedEligible: true
            ),
            Case(
                name: "eligibility false",
                offer: PrimerStoreOffer(kind: .freeTrial, price: "$0.00", period: "week", units: 1, periods: 1, eligible: false),
                expectedTail: [.enumeration("free_trial"), .text("$0.00"), .text("week"), .number(1), .number(1), .bool(false)],
                expectedKind: "free_trial", expectedPrice: "$0.00", expectedPeriod: "week",
                expectedUnits: 1, expectedPeriods: 1, expectedHasEligible: true, expectedEligible: false
            ),
        ]

        let plan = Self.offerReadingPlan()
        for entry in cases {
            let product = PrimerStoreProduct(
                id: "com.example.pro", title: "Pro", price: "$59.99", period: "year",
                perMonth: "$5.00", owned: false, offer: entry.offer)
            let expected: [NuxMachineValue] = [
                .text("com.example.pro"), .text("Pro"), .text("$59.99"), .text("year"),
                .text("$5.00"), .bool(false),
            ] + entry.expectedTail

            let service = FakeStore(products: [product])
            let store = PrimerStore(service: service, person: Self.her, publication: Self.version)
            let direct = try await store.perform(Self.call("product", [
                NuxMachineField(name: "ios", value: .text("com.example.pro")),
            ])).value
            XCTAssertEqual(direct, .answer(expected), entry.name)

            let edge = try NuxMachineEdge(plan: plan, store: store, bytes: NoFolderFiles(), onReport: { _ in })
            do {
                await edge.start(event: "opened", now: Self.nine)
                await edge.storeAnswered()
                await edge.frame(elapsedSeconds: 1.0 / 60.0, now: Self.nine + 100)
                let fault = await edge.fault
                XCTAssertNil(fault, "\(entry.name): machine refused reply with \(String(describing: fault))")
                let decided = try await edge.slot("decided")
                let hasOffer = try await edge.slot("has_offer")
                let offerKind = try await edge.slot("offer_kind")
                let offerPrice = try await edge.slot("offer_price")
                let offerPeriod = try await edge.slot("offer_period")
                let offerUnits = try await edge.slot("offer_units")
                let offerPeriods = try await edge.slot("offer_periods")
                let hasEligible = try await edge.slot("has_eligible")
                let eligible = try await edge.slot("eligible")
                XCTAssertEqual(decided, .bool(true), entry.name)
                XCTAssertEqual(hasOffer, .bool(entry.offer != nil), entry.name)
                XCTAssertEqual(offerKind, .text(entry.expectedKind), entry.name)
                XCTAssertEqual(offerPrice, .text(entry.expectedPrice), entry.name)
                XCTAssertEqual(offerPeriod, .text(entry.expectedPeriod), entry.name)
                XCTAssertEqual(offerUnits, .number(entry.expectedUnits), entry.name)
                XCTAssertEqual(offerPeriods, .number(entry.expectedPeriods), entry.name)
                XCTAssertEqual(hasEligible, .bool(entry.expectedHasEligible), entry.name)
                XCTAssertEqual(eligible, .bool(entry.expectedEligible), entry.name)
                try await edge.close()
            } catch {
                try? await edge.close()
                throw error
            }
        }
    }

    // MARK: Product read timeout (UNIV-7986)

    /// A plan whose `begin` task waits on `not pending(plan)` before opening
    /// `card`, mirroring Stillwater's paywall wait.
    private static func waitingForProductPlan(exitAfterTwoSeconds: Bool = false) -> NuxMachinePlanSource {
        let earlyExit = exitAfterTwoSeconds ? "\n\n  task quit_early  when asked\n    after(2s, close)" : ""
        let main = """
        use product from "nux/store"

        routes nav
          card "/"

        event client opened()

        component Waiter
          resource plan = product(ios="com.example.pro.yearly", android="pro_yearly")

          state asked = false
          state decided = false
          state timed_out = false
          state shown_price = ""

          on opened
            ask

          action ask
            asked = true

          task begin  when asked and not pending(plan) and here
            change(decide)\(earlyExit)

          action decide
            asked = false
            decided = true
            timed_out = failed(plan)
            if not failed(plan)
              shown_price = plan.price
            nav = push(nav, path("card"))

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Card(price=shown_price, close=close)  presentation="cover"

        component Card
          props
            price: string
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text price color=#eef3f1 font-size=16 id="price"
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return NuxMachinePlanSource(
            files: [NuxMachineSourceFile(path: "main.pr", text: main + "\n")],
            assets: [], root: "main", app: "app", experience: "waiter", version: 1)
    }

    private static let nine: Int64 = 9 * 3_600_000

    /// A product read whose store never answers stays pending just before
    /// `PrimerStore.productReadTimeout` (5 s), fails with `timeout` at 5 s, and
    /// unblocks a Nux task waiting on `not pending(plan)`. A late store reply
    /// arriving after 5 s changes nothing and does not answer or fail twice.
    func testAProductReadThatNeverAnswersTimesOutAtFiveSecondsAndIgnoresALateReply() async throws {
        XCTAssertEqual(PrimerStore.productReadTimeout, 5)
        let clock = VirtualClock()
        let service = HoldingStore()
        let store = PrimerStore(service: service, person: Self.her, publication: Self.version, sleepProvider: clock)
        let edge = try NuxMachineEdge(plan: Self.waitingForProductPlan(), store: store,
                                        bytes: NoFolderFiles(), onReport: { _ in })
        do {
            await edge.start(event: "opened", now: Self.nine)
            await service.waitUntilAsked(1)
            await clock.waitUntilSleepsStarted(1)

            // Just before 5 s: still pending, task has not run.
            clock.advance(by: PrimerStore.productReadTimeout - 0.001)
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: Self.nine + 4_999)
            let beforeDecided = try await edge.slot("decided")
            XCTAssertEqual(beforeDecided, .bool(false), "product read settled before 5 s")
            let beforeStack = await edge.stack
            XCTAssertEqual(beforeStack.map(\.route), [], "screen opened before 5 s")

            // At 5 s: fails with `timeout`, unblocking `task begin`.
            clock.advance(by: 0.001)
            await edge.storeAnswered()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: Self.nine + 5_000)
            let decided = try await edge.slot("decided")
            let timedOut = try await edge.slot("timed_out")
            let shownPrice = try await edge.slot("shown_price")
            let stack = await edge.stack
            XCTAssertEqual(decided, .bool(true), "task waiting on not pending(plan) did not run after timeout")
            XCTAssertEqual(timedOut, .bool(true))
            XCTAssertEqual(shownPrice, .text(""))
            XCTAssertEqual(stack.map(\.route), ["card"])
            let replies = await edge.log.compactMap { entry -> NuxMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            guard replies.count == 1, case .failure(let failure) = replies[0] else {
                return XCTFail("expected one timeout failure reply, got \(replies)")
            }
            XCTAssertEqual(failure.code, .timeout)

            // Late store reply after 5 s: changes nothing and delivers no second reply.
            let countBeforeLate = await edge.log.count
            service.answer(id: "com.example.pro.yearly", with: Self.yearly)
            await Task.yield()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: Self.nine + 6_000)
            let afterLate = await Array(edge.log.dropFirst(countBeforeLate))
            XCTAssertFalse(afterLate.contains { entry in
                if case .reply = entry { return true }
                if case .dropped = entry { return true }
                return false
            }, "late reply after timeout reached the edge: \(afterLate)")
            let priceAfterLate = try await edge.slot("shown_price")
            XCTAssertEqual(priceAfterLate, .text(""))
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
        } catch {
            service.answer(id: "com.example.pro.yearly", with: nil)
            try? await edge.close()
            throw error
        }
    }

    /// A product read that answers before 5 s returns normally, cancels its
    /// deadline timer, and advancing past 5 s fires no timeout.
    func testAProductReadBeforeFiveSecondsAnswersAndCancelsItsDeadline() async throws {
        let clock = VirtualClock()
        let service = HoldingStore()
        let store = PrimerStore(service: service, person: Self.her, publication: Self.version, sleepProvider: clock)
        let task = store.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
        ]))
        await service.waitUntilAsked(1)
        await clock.waitUntilSleepsStarted(1)

        clock.advance(by: 2)
        service.answer(id: "com.example.pro.yearly", with: Self.yearly)
        let reply = try await task.value
        XCTAssertEqual(reply, PrimerStore.reply(Self.yearly))

        // Wait briefly on cooperative scheduling for timer cancellation to settle.
        for _ in 0..<20 where clock.activeCount > 0 { await Task.yield() }
        XCTAssertEqual(clock.activeCount, 0, "deadline sleep stayed active after early reply")
        XCTAssertEqual(clock.canceledCount, 1, "deadline sleep was not canceled")
        clock.advance(by: 10)
    }

    /// Two product reads started at different times carry independent 5 s
    /// deadlines and time out at their own 5 s marks.
    func testTwoStaggeredProductReadsTimeOutIndependently() async throws {
        let clock = VirtualClock()
        let service = HoldingStore()
        let store = PrimerStore(service: service, person: Self.her, publication: Self.version, sleepProvider: clock)

        let first = store.perform(NuxMachineCall(
            id: NuxMachineCallID(record: 1, generation: 1, counter: 1),
            externName: "product", awaited: true, place: .client,
            arguments: [NuxMachineField(name: "ios", value: .text("com.example.first"))]))
        await service.waitUntilAsked(1)
        await clock.waitUntilSleepsStarted(1)

        clock.advance(by: 2)
        let second = store.perform(NuxMachineCall(
            id: NuxMachineCallID(record: 1, generation: 1, counter: 2),
            externName: "product", awaited: true, place: .client,
            arguments: [NuxMachineField(name: "ios", value: .text("com.example.second"))]))
        await service.waitUntilAsked(2)
        await clock.waitUntilSleepsStarted(2)

        let firstDone = Flag()
        let secondDone = Flag()
        let watchFirst = Task { () -> NuxMachineReply in
            let r = try! await first.value
            firstDone.set()
            return r
        }
        let watchSecond = Task { () -> NuxMachineReply in
            let r = try! await second.value
            secondDone.set()
            return r
        }

        // At t = 4.999: neither has timed out.
        clock.advance(by: 2.999)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(firstDone.value, "first read timed out before t = 5")
        XCTAssertFalse(secondDone.value, "second read timed out before t = 7")

        // At t = 5.0: first times out; second stays pending.
        clock.advance(by: 0.001)
        let firstReply = await watchFirst.value
        guard case .failure(let f1) = firstReply else { return XCTFail("first answered \(firstReply)") }
        XCTAssertEqual(f1.code, .timeout)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(secondDone.value, "second read timed out with the first at t = 5")

        // At t = 6.999: second is still pending.
        clock.advance(by: 1.999)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(secondDone.value, "second read timed out before t = 7")

        // At t = 7.0: second times out.
        clock.advance(by: 0.001)
        let secondReply = await watchSecond.value
        guard case .failure(let f2) = secondReply else { return XCTFail("second answered \(secondReply)") }
        XCTAssertEqual(f2.code, .timeout)

        service.answer(id: "com.example.first", with: nil)
        service.answer(id: "com.example.second", with: nil)
    }

    /// When a session closes or its record ends before 5 s, advancing past 5 s
    /// hands no reply into the session and leaves no fault.
    func testSessionEndingBeforeFiveSecondsHandsInNothingWhenFiveSecondsPass() async throws {
        // 1. Edge closes before 5 s: deadline is canceled and nothing arrives.
        do {
            let clock = VirtualClock()
            let service = HoldingStore()
            let store = PrimerStore(service: service, person: Self.her, publication: Self.version, sleepProvider: clock)
            let edge = try NuxMachineEdge(plan: Self.waitingForProductPlan(), store: store,
                                            bytes: NoFolderFiles(), onReport: { _ in })
            await edge.start(event: "opened", now: Self.nine)
            await service.waitUntilAsked(1)
            await clock.waitUntilSleepsStarted(1)

            clock.advance(by: 2)
            try await edge.close()
            for _ in 0..<20 where clock.activeCount > 0 { await Task.yield() }
            XCTAssertEqual(clock.activeCount, 0, "closing the edge did not cancel the pending product deadline")

            let countAfterClose = await edge.log.count
            clock.advance(by: 5)
            await Task.yield()
            let afterAdvance = await Array(edge.log.dropFirst(countAfterClose))
            XCTAssertEqual(afterAdvance, [], "advancing past 5 s after close logged \(afterAdvance)")
            let fault = await edge.fault
            XCTAssertNil(fault)
            service.answer(id: "com.example.pro.yearly", with: nil)
        }

        // 2. Record ends at 2 s via `exit`: advancing past 5 s hands no reply to the session.
        do {
            let clock = VirtualClock()
            let service = HoldingStore()
            let store = PrimerStore(service: service, person: Self.her, publication: Self.version, sleepProvider: clock)
            let edge = try NuxMachineEdge(plan: Self.waitingForProductPlan(exitAfterTwoSeconds: true), store: store,
                                            bytes: NoFolderFiles(), onReport: { _ in })
            await edge.start(event: "opened", now: Self.nine)
            await service.waitUntilAsked(1)
            await clock.waitUntilSleepsStarted(1)

            clock.advance(by: 2)
            await edge.wake(now: Self.nine + 2_000)
            let open = try await edge.recordOpen()
            XCTAssertFalse(open, "record did not end at 2 s")

            clock.advance(by: 3)
            await edge.storeAnswered()
            await edge.frame(elapsedSeconds: 1.0 / 60.0, now: Self.nine + 5_000)
            let log = await edge.log
            XCTAssertFalse(log.contains { if case .reply = $0 { return true }; return false },
                           "timeout after record ended handed a reply to the session: \(log)")
            let fault = await edge.fault
            XCTAssertNil(fault)
            try await edge.close()
            service.answer(id: "com.example.pro.yearly", with: nil)
        }
    }

    func testCancelledPurchaseStatusUsesSingleLCanceledWireValue() {
        XCTAssertEqual(NuxMachinePurchaseStatus.cancelled.rawValue, "canceled")
        XCTAssertEqual(NuxMachineReply.purchase(.cancelled), .answer([.enumeration("canceled")]))
    }

    func testPurchaseRoutesToWebBreakoutByExplicitCheckoutAndPrefersWebBreakout() async throws {
        let productShape = NuxMachineArgumentValue.shape([
            NuxMachineField(name: "id", value: .text("com.example.pro.yearly")),
        ])

        // 1. Default policy (prefersWebBreakout == false): explicit checkout="web_breakout" uses mapped web ID.
        let experienceControlled = FakeStore(
            products: [Self.yearly],
            purchaseStatus: .completed,
            breakoutPurchaseStatus: .cancelled,
            prefersWebBreakout: false
        )
        let storeA = PrimerStore(service: experienceControlled, person: Self.her, publication: Self.version)
        _ = try await storeA.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxMachineField(name: "web", value: .text("price_web_yearly")),
        ])).value

        let nativeDefaultReply = try await storeA.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
        ])).value
        XCTAssertEqual(nativeDefaultReply, .purchase(.completed))

        let explicitBreakoutReply = try await storeA.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
            NuxMachineField(name: "checkout", value: .enumeration("web_breakout")),
        ])).value
        XCTAssertEqual(explicitBreakoutReply, .answer([.enumeration("canceled")]))

        let askedA = await experienceControlled.asked
        XCTAssertEqual(askedA, [
            "product com.example.pro.yearly",
            "purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3",
            "breakout price_web_yearly for \(Self.her) from ver_paywall_3",
        ])

        // 2. prefersWebBreakout == true: omitted checkout routes mapped product to Breakout,
        // while explicit checkout="native" still forces StoreKit.
        let preferBreakout = FakeStore(
            products: [Self.yearly],
            purchaseStatus: .completed,
            breakoutPurchaseStatus: .completed,
            prefersWebBreakout: true
        )
        let storeB = PrimerStore(service: preferBreakout, person: Self.her, publication: Self.version)
        _ = try await storeB.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxMachineField(name: "web", value: .text("price_web_yearly")),
        ])).value

        let autoBreakoutReply = try await storeB.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
        ])).value
        XCTAssertEqual(autoBreakoutReply, .purchase(.completed))

        let forcedNativeReply = try await storeB.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
            NuxMachineField(name: "checkout", value: .enumeration("native")),
        ])).value
        XCTAssertEqual(forcedNativeReply, .purchase(.completed))

        // 3. Re-declaring the same iOS product without a `web` ID clears any prior web mapping.
        _ = try await storeB.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
        ])).value
        let fallbackNativeReply = try await storeB.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
        ])).value
        XCTAssertEqual(fallbackNativeReply, .purchase(.completed))

        let askedB = await preferBreakout.asked
        XCTAssertEqual(askedB, [
            "product com.example.pro.yearly",
            "breakout price_web_yearly for \(Self.her) from ver_paywall_3",
            "purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3",
            "product com.example.pro.yearly",
            "purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3",
        ])

        // 4. Conflicting web IDs on the same iOS SKU are treated as ambiguous:
        // explicit checkout="web_breakout" fails closed and prefersWebBreakout stays native.
        let conflictingStore = FakeStore(
            products: [Self.yearly],
            purchaseStatus: .completed,
            breakoutPurchaseStatus: .completed,
            prefersWebBreakout: true
        )
        let storeC = PrimerStore(service: conflictingStore, person: Self.her, publication: Self.version)
        _ = try await storeC.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxMachineField(name: "web", value: .text("price_web_a")),
        ])).value
        _ = try await storeC.perform(Self.call("product", [
            NuxMachineField(name: "ios", value: .text("com.example.pro.yearly")),
            NuxMachineField(name: "web", value: .text("price_web_b")),
        ])).value

        let ambiguousExplicit = try await storeC.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
            NuxMachineField(name: "checkout", value: .enumeration("web_breakout")),
        ])).value
        XCTAssertEqual(ambiguousExplicit, .purchase(.failed))

        let ambiguousPrefer = try await storeC.perform(Self.call("purchase", [
            NuxMachineField(name: "product", value: productShape),
        ])).value
        XCTAssertEqual(ambiguousPrefer, .purchase(.completed))

        let askedC = await conflictingStore.asked
        XCTAssertEqual(askedC, [
            "product com.example.pro.yearly",
            "product com.example.pro.yearly",
            "purchase com.example.pro.yearly for \(Self.her) from ver_paywall_3",
        ])
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

/// Controllable virtual clock implementing `SleepProviderProtocol` for
/// zero-sleep deadline tests.
private final class VirtualClock: SleepProviderProtocol, @unchecked Sendable {
    private struct Waiter {
        let id: Int
        let deadline: TimeInterval
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var nextId = 0
    private var waiters: [Waiter] = []
    private var totalStarted = 0
    private var totalCanceled = 0
    private var startObservers: [(Int, CheckedContinuation<Void, Never>)] = []

    var activeCount: Int { lock.withLock { waiters.count } }
    var canceledCount: Int { lock.withLock { totalCanceled } }

    func waitUntilSleepsStarted(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if totalStarted >= count { return true }
                startObservers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        let id = lock.withLock { () -> Int in
            nextId += 1
            return nextId
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let action = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    if Task.isCancelled {
                        totalCanceled += 1
                        return (true, [])
                    }
                    totalStarted += 1
                    waiters.append(Waiter(id: id, deadline: now + duration, continuation: continuation))
                    var wake: [CheckedContinuation<Void, Never>] = []
                    startObservers.removeAll { needed, obs in
                        if totalStarted >= needed { wake.append(obs); return true }
                        return false
                    }
                    return (false, wake)
                }
                action.1.forEach { $0.resume() }
                if action.0 {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let canceled = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                totalCanceled += 1
                return waiters.remove(at: index).continuation
            }
            canceled?.resume(throwing: CancellationError())
        }
    }

    func advance(by delta: TimeInterval) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            now += delta
            var fired: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                if waiter.deadline <= now {
                    fired.append(waiter.continuation)
                    return true
                }
                return false
            }
            return fired
        }
        ready.forEach { $0.resume() }
    }
}

/// Store service whose `product(id:)` stays pending until answered explicitly,
/// intentionally ignoring task cancellation to model a hung StoreKit request.
private final class HoldingStore: PrimerStoreService, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [String: [CheckedContinuation<PrimerStoreProduct?, any Error>]] = [:]
    private var askedIds: [String] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []

    func waitUntilAsked(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if askedIds.count >= count { return true }
                observers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func product(id: String) async throws -> PrimerStoreProduct? {
        try await withCheckedThrowingContinuation { continuation in
            let wake = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                askedIds.append(id)
                continuations[id, default: []].append(continuation)
                var ready: [CheckedContinuation<Void, Never>] = []
                observers.removeAll { needed, obs in
                    if askedIds.count >= needed { ready.append(obs); return true }
                    return false
                }
                return ready
            }
            wake.forEach { $0.resume() }
        }
    }

    func answer(id: String, with product: PrimerStoreProduct?) {
        let next = lock.withLock { () -> CheckedContinuation<PrimerStoreProduct?, any Error>? in
            guard var list = continuations[id], !list.isEmpty else { return nil }
            let first = list.removeFirst()
            continuations[id] = list
            return first
        }
        next?.resume(returning: product)
    }

    func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus { .failed }
    func restore(for person: UInt64) async -> PrimerPurchaseStatus { .failed }
}
#endif
