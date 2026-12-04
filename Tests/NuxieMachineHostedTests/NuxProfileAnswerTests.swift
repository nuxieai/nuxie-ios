#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import NuxieMachine
import NuxieMachineTestSupport
import UIKit
import XCTest

/// Her answers arriving with her profile (part C of UNIV-7755): the host
/// names the copies its sessions ask with as a profile request leaves, holds
/// the answers the reply carried, and hands one to a session's launch or
/// return only under the hand-in rule; otherwise the session asks
/// `POST /nux` `ask_if_current` as before, once. The oracles:
///
/// - the rule as the brief for this part states it (`BUILD-27`, "The
///   hand-in rule"), four conditions, each failing alone in a row of its
///   own;
/// - the bytes: the conversation's pinned vectors (the machine suite's
///   `Fixtures/conversation`), and for Stillwater the walk the parent's
///   person authority keeps (`stillwater-walk.*.bin`, copied with their
///   provenance into `Fixtures/bytes/stillwater-walk`), never bytes made
///   here;
/// - Stillwater's own source: `main.nux` starts the paywall on
///   `onboarding_completed` for a free person who is not pro, and
///   `main.test.nux` test 1 walks it so.
@MainActor
final class NuxProfileAnswerTests: XCTestCase {
    private var directory: URL!
    private var window: UIWindow?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// A wait no check reaches, so only an answer settles a launch's ask.
    private static let untilAnswered: TimeInterval = 600

    /// A host over the bytes folder `folder` that reaches `server`, begun
    /// for her but not yet listed, in a folder of its own named `name`; the
    /// view controller it presents from; and the folder's publication and
    /// asset base, to list it with.
    private func make(_ server: WalkServer, folder: String = "two-starts-first", name: String = "host",
                       store: any NuxStoreService = NoStore(), askWait: TimeInterval = NuxHost.launchAskWait)
        async throws -> Begun {
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = NuxHost(presentingFrom: { presenting }, askWait: askWait)
        let place = directory.appendingPathComponent(name, isDirectory: true)
        await host.begin(NuxExperienceServices(directory: place,
                                               files: NuxFiles(directory: place.appendingPathComponent("files"),
                                                               session: .shared),
                                               store: store, install: UUID(), tracks: NoTracks(), transport: server))
        host.personIs(her)
        let base = try bytesFolder(folder).deletingLastPathComponent()
        let publication = try XCTUnwrap(NuxFixture.publications([folder], under: base).first)
        return Begun(host: host, presenting: presenting, publication: publication, base: base)
    }

    @MainActor
    private struct Begun {
        let host: NuxHost
        let presenting: UIViewController
        let publication: NuxPublication
        let base: URL

        var experience: String { publication.experienceId }

        /// Her profile lists the publication.
        func list() async {
            await host.profile([publication], assetBase: base, person: her, admission: 1)
        }

        /// An answer for the publication's plan.
        func answer(_ body: Data, plan: String? = nil) -> NuxProfileAnswer {
            NuxProfileAnswer(experienceId: experience, planSha256: plan ?? publication.plan.sha256, body: body)
        }
    }

    // MARK: The launch

    /// A cold launch whose profile carried her answer, heard before the
    /// Experience opened: its session takes it and walks on, and no
    /// `ask_if_current` is posted. A cold launch holds no copy, so the
    /// request named none, and the app is open.
    func testALaunchWhoseProfileCarriedTheAnswerAsksTheServerNothing() async throws {
        let server = WalkServer()
        let begun = try await make(server, askWait: Self.untilAnswered)
        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertEqual(asks.copies, [], "a cold launch holds no copy")
        XCTAssertTrue(asks.open, "the app is open")
        await begun.host.profileAnswered([begun.answer(Vectors.answerCurrent)], to: asks)
        await begun.list()
        try await waitFor("the launch walks on and takes a copy") { await server.kinds.contains(.takeCopy) }
        let kinds = await server.kinds
        XCTAssertFalse(kinds.contains(.askIfCurrent), "the launch asked the server: \(kinds)")
        await begun.host.end()
    }

    /// A launch whose profile request is out waits for its reply before it
    /// asks; a reply that carried nothing for it leaves it to ask the server,
    /// once, with no copy.
    func testALaunchWaitsForTheProfileOutThenAsksOnceWhenItCarriedNothing() async throws {
        let server = WalkServer()
        let begun = try await make(server, askWait: Self.untilAnswered)
        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        await begun.list()
        try await waitUntil("the Experience opens") { begun.host.told(begun.experience) != nil }
        try await Task.sleep(nanoseconds: 500_000_000)
        let early = await server.kinds
        XCTAssertEqual(early, [], "the launch asked before the profile's reply")

        await begun.host.profileAnswered([], to: asks)
        try await waitFor("the launch walks on and takes a copy") { await server.kinds.contains(.takeCopy) }
        let heard = await server.asks
        XCTAssertEqual(heard.map(\.body), [Vectors.askHoldingNone], "one ask, with no copy")
        await begun.host.end()
    }

    // MARK: The hand-in rule, row by row

    /// The rows: a return whose request named the copy its session asks
    /// with, and whose reply carried an answer for it. In the first row
    /// every condition holds, and the answer, that the copy is not current,
    /// is handed in: the copy is let go and nothing is asked. In each other
    /// row one condition fails alone, and the answer is dropped: the session
    /// asks the server once, which answers that its copy is current, so the
    /// record runs on. (Condition 1, an answer heard from the network in
    /// this process, is the profile channel's: a reply that is not, a
    /// failure, a 304 or a cached profile, hands the host no answer, which is
    /// the row "nothing".)
    private enum Row: String, CaseIterable {
        case handed
        /// The reply carried no answer for it.
        case nothing
        /// 2: the answer is for another plan.
        case otherPlan
        /// 4: the request named the copy, and its bytes changed since.
        case copyChanged
        /// 4: the request named nothing for it, and it holds a copy.
        case namedNothing
    }

    func testTheHandInRuleRowByRow() async throws {
        for row in Row.allCases {
            let server = WalkServer()
            let begun = try await recordUp(server, name: row.rawValue)
            let presenter = try XCTUnwrap(begun.host.presenter(begun.experience), row.rawValue)
            begun.host.presence(here: false)
            try await Task.sleep(nanoseconds: 300_000_000)

            let said = await begun.host.profileAsks(for: her)
            let asks = try XCTUnwrap(said, row.rawValue)
            let copy = try XCTUnwrap(asks.copies.first, "\(row): the session asks with its copy, and is named")
            XCTAssertEqual(asks.copies.map(\.experienceId), [begun.experience], row.rawValue)
            XCTAssertEqual(copy.planSha256, begun.publication.plan.sha256, row.rawValue)
            XCTAssertFalse(asks.open, "\(row): she is away")
            var answers = [begun.answer(Vectors.answerNotCurrent)]
            var sent = asks
            switch row {
            case .handed: break
            case .nothing: answers = []
            case .otherPlan: answers = [begun.answer(Vectors.answerNotCurrent, plan: String(repeating: "0", count: 64))]
            case .copyChanged:
                sent = NuxProfileAsks(round: asks.round, person: her, open: asks.open, copies: [
                    NuxProfileCopy(experienceId: copy.experienceId, planSha256: copy.planSha256,
                                   body: copy.body + Data([0])),
                ])
            case .namedNothing:
                sent = NuxProfileAsks(round: asks.round, person: her, open: asks.open, copies: [])
            }
            let before = await server.asks.count
            begun.host.presence(here: true)
            try await Task.sleep(nanoseconds: 300_000_000)
            let waited = await server.asks.count
            XCTAssertEqual(waited, before, "\(row): the return asked before the profile's reply")
            await begun.host.profileAnswered(answers, to: sent)

            if row == .handed {
                try await waitUntil("\(row): the copy is let go") { begun.host.presenter(begun.experience) == nil }
                try await Task.sleep(nanoseconds: 500_000_000)
                let after = await server.asks.count
                XCTAssertEqual(after, before, "\(row): the return asked the server")
                // Never twice: the next return, with no profile out, asks.
                begun.host.presence(here: false)
                try await Task.sleep(nanoseconds: 300_000_000)
                begun.host.presence(here: true)
                try await waitFor("\(row): the next return asks") { await server.asks.count == before + 1 }
            } else {
                try await waitFor("\(row): the return asks") { await server.asks.count == before + 1 }
                try await Task.sleep(nanoseconds: 500_000_000)
                let after = await server.asks.count
                XCTAssertEqual(after, before + 1, "\(row): asked more than once")
                XCTAssertTrue(begun.host.presenter(begun.experience) === presenter,
                              "\(row): the dropped answer let the copy go")
            }
            await begun.host.end()
            window?.isHidden = true
            window = nil
        }
    }

    /// Condition 3: a session that asks nothing (a start it made is not yet
    /// taken by the server) is not handed the answer, and, as before, asks
    /// nothing. A session that asks nothing is never named.
    func testASessionThatAsksNothingIsNotHandedTheAnswer() async throws {
        let server = WalkServer()
        let begun = try await make(server)
        await begun.list()
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        try await Task.sleep(nanoseconds: 500_000_000)
        await server.leaveReportsUntaken()
        await begun.host.offer(opened())
        try await sheetUp(begun.presenting)
        try await Task.sleep(nanoseconds: 500_000_000)
        let presenter = try XCTUnwrap(begun.host.presenter(begun.experience))
        begun.host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertEqual(asks.copies, [], "a session that asks nothing was named")
        let before = await server.asks.count
        begun.host.presence(here: true)
        await begun.host.profileAnswered([begun.answer(Vectors.answerNotCurrent)], to: asks)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let after = await server.asks.count
        XCTAssertEqual(after, before, "a session that asks nothing asked")
        XCTAssertTrue(begun.host.presenter(begun.experience) === presenter, "the answer was handed in")
        await begun.host.end()
    }

    // MARK: Stillwater

    /// A cold launch of Stillwater whose profile carries her answer (the
    /// walk's first answer: a free person, not pro) posts no
    /// `ask_if_current`; the event that starts it shows the paywall, as
    /// Stillwater's `start` does only when `pro` is false.
    func testStillwaterWithHerAnswerInTheProfileAsksNothingAndShowsThePaywall() async throws {
        try await stillwaterColdLaunch(answerInProfile: true)
    }

    /// The same launch with no answer in the profile asks once, with the
    /// walk's own ask, and the walk's answer reaches the same state.
    func testStillwaterWithoutHerAnswerAsksOnceAndShowsThePaywall() async throws {
        try await stillwaterColdLaunch(answerInProfile: false)
    }

    private func stillwaterColdLaunch(answerInProfile: Bool) async throws {
        let walk = try StillwaterWalk.first()
        let server = WalkServer(askAnswer: walk.reply)
        let begun = try await make(server, folder: "stillwater-walk", store: StillwaterStore(),
                                    askWait: Self.untilAnswered)
        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertEqual(asks.copies, [], "a cold launch holds no copy")
        await begun.list()
        try await waitUntil("Stillwater opens") { begun.host.told(begun.experience) != nil }
        await begun.host.profileAnswered(answerInProfile ? [begun.answer(walk.reply)] : [], to: asks)
        await begun.host.offer(NuxEvent(name: "onboarding_completed", at: Date().addingTimeInterval(5), values: [:],
                                        person: her))
        try await waitUntil("the paywall presents", seconds: 20) { begun.presenting.presentedViewController != nil }
        let edge = try XCTUnwrap(begun.host.presenter(begun.experience)?.edge, "no record runs")
        let top = try await edge.topRoute()
        XCTAssertEqual(top?.route, "paywall")
        // `pro` is a resource, which no slot holds. Stillwater's `start`
        // pushes the paywall only for a free person who is not pro and owns
        // neither plan, and only that branch sets `offer_ahead`.
        let offerAhead = try await edge.slot("offer_ahead")
        XCTAssertEqual(offerAhead, .bool(true), "start did not take the branch for a free person who is not pro")
        let heard = await server.asks
        if answerInProfile {
            XCTAssertEqual(heard.map(\.body), [], "the launch asked the server")
        } else {
            XCTAssertEqual(heard.map(\.body), [walk.ask], "one ask, the walk's")
        }
        await begun.host.end()
    }

    // MARK: Helpers

    /// A host whose record runs on the device's session, its sheet up: the
    /// launch asked the server (no profile was out), and an event started
    /// the record, which holds a copy.
    private func recordUp(_ server: WalkServer, name: String) async throws -> Begun {
        let begun = try await make(server, name: name)
        await begun.list()
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)
        await begun.host.offer(opened())
        try await sheetUp(begun.presenting)
        try await Task.sleep(nanoseconds: 300_000_000)
        return begun
    }

    /// The event that starts a record of a `two-starts` Experience.
    private func opened() -> NuxEvent {
        NuxEvent(name: "opened", at: Date().addingTimeInterval(5), values: [:], person: her)
    }

    /// Wait until the sheet on top of `presenting` is up and its page drawn.
    private func sheetUp(_ presenting: UIViewController) async throws {
        try await waitUntil("the sheet is up") {
            guard let sheet = presenting.presentedViewController as? NuxieMachineSegmentController else { return false }
            return !sheet.isBeingPresented && sheet.transitionCoordinator == nil && !sheet.modalReasons.contains(.loading)
        }
    }
}

// MARK: The host's rounds alone

/// The rounds and the hand-in rule without a session: the rule's table, and
/// what a round holds and for how long. The oracle is the brief's rule and
/// its "What must hold": never handed twice, never to another person, thrown
/// away with a change of person or a clear.
@MainActor
final class NuxProfileRoundsTests: XCTestCase {
    private let plan = String(repeating: "a", count: 64)
    private let otherPlan = String(repeating: "b", count: 64)
    private let copy = Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x03, 0x01])
    private let body = Data([0x4e, 0x55, 0x58, 0x43, 0x04, 0x03])

    func testTheRuleRowByRow() {
        let named = NuxProfileRounds.Held(planSha256: plan, body: body, sent: copy)
        let unnamed = NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil)
        let rows: [(String, NuxProfileRounds.Held, String, Data?, Bool, Bool)] = [
            ("named, the copy's bytes unchanged", named, plan, copy, true, true),
            ("named nothing, and it holds no copy", unnamed, plan, Data([1]), false, true),
            ("2: another plan", named, otherPlan, copy, true, false),
            ("2: another plan, named nothing", unnamed, otherPlan, Data([1]), false, false),
            ("3: the session asks nothing", named, plan, nil, true, false),
            ("3: the session asks nothing, named nothing", unnamed, plan, nil, false, false),
            ("4: named, and its bytes changed", named, plan, copy + Data([0]), true, false),
            ("4: named, and it holds no copy now", named, plan, Data([1]), false, false),
            ("4: named nothing, and it holds a copy", unnamed, plan, Data([1]), true, false),
        ]
        for (name, held, plan, asksNow, holdsCopy, expected) in rows {
            XCTAssertEqual(NuxProfileRounds.answers(held, plan: plan, asksNow: asksNow, holdsCopy: { holdsCopy }),
                           expected, name)
        }
    }

    private func kept(_ person: UInt64 = her, _ experience: String = "e") -> NuxDisk.Kept {
        NuxDisk.Kept(person: person, experience: experience, plan: plan)
    }

    private func asks(_ round: UInt64, _ person: UInt64 = her, copies: [NuxProfileCopy] = []) -> NuxProfileAsks {
        NuxProfileAsks(round: round, person: person, open: true, copies: copies)
    }

    private func answer(_ experience: String = "e", plan: String? = nil) -> NuxProfileAnswer {
        NuxProfileAnswer(experienceId: experience, planSha256: plan ?? self.plan, body: body)
    }

    /// An ask waits while her round is out and takes the answer it brought,
    /// with the copy the request named for it; then nothing is held.
    func testAnAskWaitsForTheRoundOutAndTakesItsAnswerOnce() async {
        let rounds = NuxProfileRounds()
        let round = rounds.begin(for: her)
        let took = Took()
        let taking = Task { @MainActor in
            let held = await rounds.take(self.kept())
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet, "the ask did not wait for the round")
        rounds.answered([answer()], to: asks(round, copies: [NuxProfileCopy(experienceId: "e", planSha256: plan,
                                                                             body: copy)]))
        let taken = await taking.value
        XCTAssertEqual(taken, NuxProfileRounds.Held(planSha256: plan, body: body, sent: copy))
        let again = await rounds.take(kept())
        XCTAssertNil(again, "an answer was handed twice")
    }

    /// An answer for an Experience whose copy was named on another plan is
    /// not that copy's answer, and is not held.
    func testAnAnswerOnAnotherPlanThanTheNamedCopyIsNotHeld() async {
        let rounds = NuxProfileRounds()
        let round = rounds.begin(for: her)
        rounds.answered([answer(plan: plan)], to: asks(round, copies: [
            NuxProfileCopy(experienceId: "e", planSha256: otherPlan, body: copy),
        ]))
        let taken = await rounds.take(kept())
        XCTAssertNil(taken)
    }

    /// A reply older than one of hers already heard holds nothing; a round
    /// no longer out holds nothing; a reply for someone else holds nothing.
    func testOnlyTheNewestReplyOfHerRoundsOutHoldsAnswers() async {
        let rounds = NuxProfileRounds()
        let older = rounds.begin(for: her)
        let newer = rounds.begin(for: her)
        rounds.answered([answer("new")], to: asks(newer))
        rounds.answered([answer("old")], to: asks(older))
        let new = await rounds.take(kept(her, "new"))
        let old = await rounds.take(kept(her, "old"))
        XCTAssertNotNil(new)
        XCTAssertNil(old, "an older reply was held")

        rounds.answered([answer("late")], to: asks(newer))
        let late = await rounds.take(kept(her, "late"))
        XCTAssertNil(late, "a round settled twice")

        let his = rounds.begin(for: him)
        rounds.keepOnly(her)
        rounds.answered([answer("his")], to: asks(his, him))
        let heldForHim = await rounds.take(kept(him, "his"))
        XCTAssertNil(heldForHim, "a round of someone no longer here held an answer")
    }

    /// What is held goes as she leaves, as a newer round of hers begins, and
    /// with a clear; a clear lets an ask that waits go on with nothing.
    func testWhatIsHeldGoesWhenItsLaunchOrReturnIsOver() async {
        let rounds = NuxProfileRounds()
        rounds.answered([answer()], to: asks(rounds.begin(for: her)))
        rounds.dropHeld()
        let afterLeaving = await rounds.take(kept())
        XCTAssertNil(afterLeaving, "held past her leaving")

        rounds.answered([answer()], to: asks(rounds.begin(for: her)))
        let next = rounds.begin(for: her)
        rounds.answered([], to: asks(next))
        let afterNewer = await rounds.take(kept())
        XCTAssertNil(afterNewer, "held past a newer round")

        _ = rounds.begin(for: her)
        let waiting = Task { @MainActor in await rounds.take(self.kept()) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        rounds.dropAll()
        let cleared = await waiting.value
        XCTAssertNil(cleared)
    }
}

/// Whether a take has returned.
@MainActor
private final class Took {
    var yet = false
}

// MARK: Fakes

private struct NoStore: NuxStoreService {
    func product(id: String) async throws -> NuxStoreProduct? { nil }
    func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
        .failed
    }
    func restore(for person: UInt64) async -> NuxPurchaseStatus { .failed }
}

/// Stillwater's three products, as the stand-in store answers them, none
/// owned.
private struct StillwaterStore: NuxStoreService {
    func product(id: String) async throws -> NuxStoreProduct? {
        NuxieMachineStandInStore.products.first { $0.id == id }.map { product in
            NuxStoreProduct(id: product.id, title: product.title, price: product.price, period: product.period,
                            trialDays: product.trialDays, perMonth: product.perMonth, owned: false)
        }
    }
    func purchase(id: String, for person: UInt64, from publication: NuxPublication) async -> NuxPurchaseStatus {
        .failed
    }
    func restore(for person: UInt64) async -> NuxPurchaseStatus { .failed }
}

private struct NoTracks: NuxTrackService {
    func capture(_ track: NuxTrack) async -> Bool { true }
}

/// The bytes the server and the device share, as the parent's
/// `nux-conversation` tests pin them (the machine suite's
/// `Fixtures/conversation/vectors.json`, with its provenance).
private enum Vectors {
    /// `ask-holding-none`: an ask with no copy.
    static let askHoldingNone = hex("4e55584306030000")
    /// `answer-current-has-7`: the copy, none, is current.
    static let answerCurrent = hex("4e55584304030001000001070000000000000000000000")
    /// `answer-not-current`: the copy is not current; she is elsewhere.
    static let answerNotCurrent = hex("4e55584304030000010200000000000000010000000000")
    /// `copy-none`: no copy for this device.
    static let copyNone = hex("4e55584308030000")

    /// The answer that the server took every item up to `number`: taken-5's
    /// header, then the number, as the form writes a `u64`.
    static func taken(_ number: UInt64) -> Data {
        hex("4e555843030300") + withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }

    static func hex(_ text: String) -> Data {
        Data(stride(from: 0, to: text.count, by: 2).map { at in
            let start = text.index(text.startIndex, offsetBy: at)
            return UInt8(text[start..<text.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}

/// The first exchange of the Stillwater walk the parent's person authority
/// keeps: the first launch's ask, with no copy, and the server's reply,
/// her two answers as a free person and no copy (`bytes/stillwater-walk`,
/// whose provenance names each file).
private struct StillwaterWalk {
    let ask: Data
    let reply: Data

    static func first() throws -> StillwaterWalk {
        let folder = try bytesFolder("stillwater-walk")
        return StillwaterWalk(ask: try Data(contentsOf: folder.appendingPathComponent("01.ask-if-current.bin")),
                              reply: try Data(contentsOf: folder.appendingPathComponent("01.ask-if-current.reply.bin")))
    }
}

/// A server that hears each request in the order it came and answers with
/// pinned bytes: each ask with `askAnswer`, each report with its own number
/// taken, a take with no copy.
private actor WalkServer: NuxTransport {
    struct Heard: Equatable {
        let kind: NuxRequest.Kind
        let body: Data
        let open: Bool
    }

    private(set) var heard: [Heard] = []
    private let askAnswer: Data
    private var takesReports = true

    init(askAnswer: Data = Vectors.answerCurrent) {
        self.askAnswer = askAnswer
    }

    var kinds: [NuxRequest.Kind] { heard.map(\.kind) }
    var asks: [Heard] { heard.filter { $0.kind == .askIfCurrent } }

    /// Answer no report from now: each stays for the next post.
    func leaveReportsUntaken() { takesReports = false }

    func post(_ request: NuxRequest, for person: UInt64) async -> NuxReply {
        heard.append(Heard(kind: request.kind, body: request.body, open: request.open))
        switch request.kind {
        case .askIfCurrent:
            return .answer(askAnswer)
        case .report:
            // A report's number: the eight bytes after its header.
            guard takesReports, request.body.count >= 15 else { return .later("status_503") }
            let number = request.body.dropFirst(7).prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
            return .answer(Vectors.taken(number))
        case .takeCopy:
            return .answer(Vectors.copyNone)
        case .askAboutCall:
            return .later("status_503")
        }
    }
}

/// Wait, a little at a time, until `done`, or fail the test after `seconds`.
@MainActor
private func waitFor(_ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line,
                     _ done: () async throws -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try await !done() {
        guard Date() < deadline else { return XCTFail("timed out waiting until \(what)", file: file, line: line) }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

private let her: UInt64 = 1
private let him: UInt64 = 2
#endif
