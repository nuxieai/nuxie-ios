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

    /// UNIV-8056: a session whose record has ended still holds its copy
    /// until the server takes the ending report, even though `recordOpen()`
    /// is false. While that ending is untaken in the same process:
    /// - `profileAsks` names the ended copy (its ask carries a copy);
    /// - a profile reply made for a request that named no copy is not handed
    ///   in on return, so the session posts `ask_if_current` with the ended
    ///   copy's own bytes;
    /// - the ended copy stays held while the ending report remains untaken,
    ///   and once the server takes reports again the ending report is sent
    ///   under its number and the ended copy is let go.
    func testAnEndedCopyWithAnUntakenEndingIsNamedAndRefusesANoCopyProfileAnswer() async throws {
        let server = WalkServer()
        let begun = try await make(server, name: "ended-copy-untaken-ending", askWait: Self.untilAnswered)
        await begun.list()
        try await waitFor("the launch takes a copy") { await server.kinds.contains(.takeCopy) }
        // The record begun from the empty copy is over first.
        try await Task.sleep(nanoseconds: 500_000_000)

        let beforeStart = await server.reports.count
        await begun.host.offer(opened())
        try await sheetUp(begun.presenting)
        try await waitFor("the record's start is reported and taken") {
            await server.reports.count > beforeStart
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        // Reports go untaken from here, so closing the sheet ends the record
        // (`recordOpen() == false`) while the ended copy remains held.
        await server.leaveReportsUntaken()
        let beforeClose = await server.reports.count
        try await swipeClosed(begun.presenting)
        try await waitUntil("the sheet is gone") { begun.presenting.presentedViewController == nil }
        try await waitFor("the ending report is posted and untaken") {
            await server.reports.count > beforeClose
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let untakenReports = await server.reports.dropFirst(beforeClose)
        let untakenNumbers = Set(untakenReports.compactMap(\.number))
        XCTAssertFalse(untakenNumbers.isEmpty, "the ending report was not posted")

        begun.host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        // 1. `profileAsks` must still name the ended copy because its ask carries one.
        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertEqual(asks.copies.map(\.experienceId), [begun.experience],
                       "an ended copy whose ending is untaken was not named")
        if let named = asks.copies.first {
            XCTAssertEqual(named.planSha256, begun.publication.plan.sha256)
            XCTAssertEqual(NuxProfileRounds.askCarriesCopy(named.body), true,
                           "the named ask did not carry a copy")
            XCTAssertNotEqual(named.body, Vectors.askHoldingNone)
        }

        // 2. A profile reply whose request named no copy (carrying `answerNotCurrent`)
        //    must be refused on return, so the device posts `ask_if_current` with
        //    the ended copy's own bytes instead of dropping the copy.
        let unnamed = NuxProfileAsks(round: asks.round, person: her, open: asks.open, copies: [])
        let asksBeforeReturn = await server.asks.count
        begun.host.presence(here: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let waited = await server.asks.count
        XCTAssertEqual(waited, asksBeforeReturn, "the return asked before the profile's reply")

        await begun.host.profileAnswered([begun.answer(Vectors.answerNotCurrent)], to: unnamed)
        try await waitFor("the return refuses the no-copy answer and posts ask_if_current") {
            await server.asks.count == asksBeforeReturn + 1
        }
        let lastAsk = await server.asks.last
        let postedAsk = try XCTUnwrap(lastAsk)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(postedAsk.body), true,
                       "the posted ask did not carry the ended copy")
        if let named = asks.copies.first {
            XCTAssertEqual(postedAsk.body, named.body,
                           "the posted ask did not match the ended copy's bytes")
        }

        // 3. Because the ending report is still untaken, the ended copy is still held.
        try await Task.sleep(nanoseconds: 300_000_000)
        let stillHeldSaid = await begun.host.profileAsks(for: her)
        let stillHeld = try XCTUnwrap(stillHeldSaid)
        XCTAssertEqual(stillHeld.copies.map(\.body), [postedAsk.body],
                       "the ended copy was not still held while its ending remained untaken")

        // 4. Once the server takes reports again, the next return sends and takes
        //    the untaken ending report under its number and lets the ended copy go.
        begun.host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)
        await server.takeReportsAgain()
        let heardBeforeRecovery = await server.heard.count
        let reportsBeforeRecovery = await server.reports.count
        begun.host.presence(here: true)
        try await waitFor("the recovery return posts and takes the ending then takes a copy") {
            await server.heard.dropFirst(heardBeforeRecovery).contains { $0.kind == .takeCopy }
        }
        let recoveryReports = await server.reports.dropFirst(reportsBeforeRecovery)
        let sentNumbers = Set(recoveryReports.compactMap(\.number))
        XCTAssertTrue(untakenNumbers.isSubset(of: sentNumbers),
                      "the untaken ending report was not sent once the server took reports again")

        let afterTakenSaid = await begun.host.profileAsks(for: her)
        let afterTaken = try XCTUnwrap(afterTakenSaid)
        XCTAssertEqual(afterTaken.copies, [], "the ended copy was still held after its ending was taken")
        await begun.host.end()
    }

    /// Finding 1: leaving the app while a profile round is in flight retires
    /// that round, so a reply arriving while away cannot be handed in as the
    /// next return's answer; the return asks the server once instead.
    func testLeavingRetiresAnInFlightRoundSoItsReplyCannotAnswerTheNextReturn() async throws {
        let server = WalkServer()
        let begun = try await recordUp(server, name: "leave-retires-in-flight")
        let presenter = try XCTUnwrap(begun.host.presenter(begun.experience))

        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertTrue(asks.open, "the person is in the app when the round begins")
        XCTAssertEqual(asks.copies.map(\.experienceId), [begun.experience])

        begun.host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        await begun.host.profileAnswered([begun.answer(Vectors.answerNotCurrent)], to: asks)

        let before = await server.asks.count
        begun.host.presence(here: true)
        try await waitFor("the return asks the server instead of using the pre-leave answer") {
            await server.asks.count == before + 1
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let after = await server.asks.count
        XCTAssertEqual(after, before + 1, "expected one ask on return")
        XCTAssertTrue(begun.host.presenter(begun.experience) === presenter,
                      "the stale pre-leave answer let the copy go")
        await begun.host.end()
    }

    /// Finding 1 (still in flight on return): leaving retires the pre-leave
    /// round, so returning before that round replies does not wait on it and
    /// asks the server immediately; the late pre-leave reply is ignored.
    func testReturningBeforeAPreLeaveRoundSettlesDoesNotWaitForIt() async throws {
        let server = WalkServer()
        let begun = try await recordUp(server, name: "leave-retires-still-in-flight")
        let presenter = try XCTUnwrap(begun.host.presenter(begun.experience))

        let said = await begun.host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        XCTAssertTrue(asks.open)

        begun.host.presence(here: false)
        try await Task.sleep(nanoseconds: 300_000_000)

        let before = await server.asks.count
        begun.host.presence(here: true)
        try await waitFor("the return asks the server without waiting for the retired round") {
            await server.asks.count == before + 1
        }
        await begun.host.profileAnswered([begun.answer(Vectors.answerNotCurrent)], to: asks)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(begun.host.presenter(begun.experience) === presenter,
                      "the late pre-leave reply let the copy go")
        await begun.host.end()
    }

    /// Finding 2: a launch ask waiting on an in-flight profile round that is
    /// superseded by a return ask before the round settles must not take and
    /// discard the single-use held answer the return ask needs.
    func testSupersededAskWaitingOnProfileRoundCannotStealHeldAnswer() async throws {
        let folders = [
            "two-starts-first", "two-starts-second", "store-call",
            "tracks-its-start", "tracks-on-close", "views-picture", "views-slice-1",
        ]
        let server = WalkServer()
        let presenting = UIViewController()
        window = try sceneWindow(presenting)
        let host = NuxHost(presentingFrom: { presenting }, askWait: Self.untilAnswered)
        let place = directory.appendingPathComponent("superseded-ask", isDirectory: true)
        await host.begin(NuxExperienceServices(directory: place,
                                               files: NuxFiles(directory: place.appendingPathComponent("files"),
                                                               session: .shared),
                                               store: NoStore(), install: UUID(), tracks: NoTracks(),
                                               transport: server))
        host.personIs(her)
        let base = try bytesFolder(folders[0]).deletingLastPathComponent()
        let publications = try NuxFixture.publications(folders, under: base)

        host.presence(here: false)
        let said = await host.profileAsks(for: her)
        let asks = try XCTUnwrap(said)
        await host.profile(publications, assetBase: base, person: her, admission: 1)
        try await waitUntil("every Experience opens") {
            publications.allSatisfy { host.told($0.experienceId) != nil }
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        // Return while the round is still out, superseding each launch ask.
        host.presence(here: true)
        try await Task.sleep(nanoseconds: 200_000_000)

        let answers = publications.map {
            NuxProfileAnswer(experienceId: $0.experienceId, planSha256: $0.plan.sha256,
                             body: Vectors.answerCurrent)
        }
        await host.profileAnswered(answers, to: asks)

        try await waitFor("every Experience walks on and takes a copy") {
            await server.kinds.filter { $0 == .takeCopy }.count == publications.count
        }
        let postedAsks = await server.asks
        XCTAssertEqual(postedAsks, [],
                       "a superseded ask stole the profile answer and forced POST /nux ask_if_current")
        await host.end()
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

    /// The person swipes down the sheet on top of `presenting`, once it is
    /// up; its swipe presses Close, which ends that record.
    private func swipeClosed(_ presenting: UIViewController) async throws {
        try await sheetUp(presenting)
        let sheet = try XCTUnwrap(presenting.presentedViewController?.presentationController)
        sheet.delegate?.presentationControllerDidAttemptToDismiss?(sheet)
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
    private let copy = Vectors.askHoldingCopy
    private let askNone = Vectors.askHoldingNone
    private let body = Data([0x4e, 0x55, 0x58, 0x43, 0x04, 0x03])

    func testTheRuleRowByRow() {
        let named = NuxProfileRounds.Held(planSha256: plan, body: body, sent: copy)
        let namedV4 = NuxProfileRounds.Held(planSha256: plan, body: body, sent: Vectors.askHoldingCopyV4)
        let unnamed = NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil)
        let rows: [(String, NuxProfileRounds.Held, String, Data?, Bool)] = [
            ("named, the copy's bytes unchanged", named, plan, copy, true),
            ("named nothing, and it holds no copy", unnamed, plan, askNone, true),
            ("named, v4 copy's bytes unchanged", namedV4, plan, Vectors.askHoldingCopyV4, true),
            ("named nothing, v4 ask holds no copy", unnamed, plan, Vectors.askHoldingNoneV4, true),
            ("2: another plan", named, otherPlan, copy, false),
            ("2: another plan, named nothing", unnamed, otherPlan, askNone, false),
            ("3: the session asks nothing", named, plan, nil, false),
            ("3: the session asks nothing, named nothing", unnamed, plan, nil, false),
            ("4: named, and its bytes changed", named, plan, copy + Data([0]), false),
            ("4: named, and it holds no copy now", named, plan, askNone, false),
            ("4: named nothing, and it holds a copy", unnamed, plan, copy, false),
            ("4: named nothing, and v4 ask holds a copy", unnamed, plan, Vectors.askHoldingCopyV4, false),
            ("4: named nothing, malformed ask fails closed", unnamed, plan, Data([1]), false),
        ]
        for (name, held, plan, asksNow, expected) in rows {
            XCTAssertEqual(NuxProfileRounds.answers(held, plan: plan, asksNow: asksNow), expected, name)
        }
    }

    func testAskCarriesCopyReadsTheConversationForm() {
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingNone), false)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingCopy), true)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingNoneV4), false)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingCopyV4), true)

        // Sliced Data with a non-zero startIndex.
        let slicedNone = (Data([0xff]) + Vectors.askHoldingNone).dropFirst(1)
        let slicedCopy = (Data([0xff, 0xee]) + Vectors.askHoldingCopy).dropFirst(2)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(slicedNone), false)
        XCTAssertEqual(NuxProfileRounds.askCarriesCopy(slicedCopy), true)

        // Malformed or non-ask messages fail closed with nil.
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Data()))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingNone.dropLast()))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Data([0x00, 0x55, 0x58, 0x43, 0x06, 0x03, 0x00, 0x00])))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Vectors.answerCurrent))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Vectors.askHoldingNone + Data([0x00])))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x03, 0x00, 0x01])))
        XCTAssertNil(NuxProfileRounds.askCarriesCopy(Data([0x4e, 0x55, 0x58, 0x43, 0x06, 0x03, 0x00, 0x02])))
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
        let ask = rounds.ask(for: kept())
        let took = Took()
        let taking = Task { @MainActor in
            let held = await rounds.take(ask)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet, "the ask did not wait for the round")
        rounds.answered([answer()], to: asks(round, copies: [NuxProfileCopy(experienceId: "e", planSha256: plan,
                                                                             body: copy)]))
        let taken = await taking.value
        XCTAssertEqual(taken, NuxProfileRounds.Held(planSha256: plan, body: body, sent: copy))
        let again = await rounds.take(rounds.ask(for: kept()))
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
        let taken = await rounds.take(rounds.ask(for: kept()))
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
        let new = await rounds.take(rounds.ask(for: kept(her, "new")))
        let old = await rounds.take(rounds.ask(for: kept(her, "old")))
        XCTAssertNotNil(new)
        XCTAssertNil(old, "an older reply was held")

        rounds.answered([answer("late")], to: asks(newer))
        let late = await rounds.take(rounds.ask(for: kept(her, "late")))
        XCTAssertNil(late, "a round settled twice")

        let his = rounds.begin(for: him)
        rounds.keepOnly(her)
        rounds.answered([answer("his")], to: asks(his, him))
        let heldForHim = await rounds.take(rounds.ask(for: kept(him, "his")))
        XCTAssertNil(heldForHim, "a round of someone no longer here held an answer")
    }

    /// What is held goes as she leaves, as a newer round of hers begins, and
    /// with a clear; a clear lets an ask that waits go on with nothing.
    func testWhatIsHeldGoesWhenItsLaunchOrReturnIsOver() async {
        let rounds = NuxProfileRounds()
        rounds.answered([answer()], to: asks(rounds.begin(for: her)))
        rounds.leave()
        let afterLeaving = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(afterLeaving, "held past leaving")

        rounds.answered([answer()], to: asks(rounds.begin(for: her)))
        let next = rounds.begin(for: her)
        rounds.answered([], to: asks(next))
        let afterNewer = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(afterNewer, "held past a newer round")

        _ = rounds.begin(for: her)
        let ask = rounds.ask(for: kept())
        let waiting = Task { @MainActor in await rounds.take(ask) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        rounds.dropAll()
        let cleared = await waiting.value
        XCTAssertNil(cleared)
    }

    /// Finding 1 (rounds level): leaving retires live rounds, releases
    /// waiting asks with nothing, and prevents pre-leave asks from taking
    /// answers brought by a post-leave round; a round begun after leaving
    /// still answers a post-leave ask.
    func testLeavingRetiresAnInFlightRoundAndReleasesWaiters() async {
        let rounds = NuxProfileRounds()
        let preLeaveRound = rounds.begin(for: her)
        let preLeaveAsk = rounds.ask(for: kept())
        let took = Took()
        let waiting = Task { @MainActor in
            let held = await rounds.take(preLeaveAsk)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet)

        rounds.leave()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(took.yet, "leaving did not release waiting ask")
        let preLeaveResult = await waiting.value
        XCTAssertNil(preLeaveResult)

        // Pre-leave round settling late holds nothing.
        rounds.answered([answer()], to: asks(preLeaveRound))
        let afterLateReply = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(afterLateReply, "retired pre-leave round held an answer")

        // A round begun after leaving answers the next return's ask, and a
        // retired pre-leave ask cannot take that answer.
        let postLeaveRound = rounds.begin(for: her)
        rounds.answered([answer()], to: asks(postLeaveRound))
        let stolenByRetiredAsk = await rounds.take(preLeaveAsk)
        XCTAssertNil(stolenByRetiredAsk, "retired pre-leave ask took a post-leave answer")
        let returnResult = await rounds.take(rounds.ask(for: kept()))
        XCTAssertEqual(returnResult, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
    }

    /// Finding 2 (rounds level): starting a newer ask for the same session
    /// immediately releases an older waiting ask with nothing, and a
    /// superseded ask can never take or discard a held answer.
    func testASupersededAskReleasesImmediatelyAndCannotTakeAHeldAnswer() async {
        let rounds = NuxProfileRounds()
        let round = rounds.begin(for: her)
        let first = rounds.ask(for: kept())
        let firstTook = Took()
        let firstTask = Task { @MainActor in
            let held = await rounds.take(first)
            firstTook.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(firstTook.yet)

        // Supersede while round is still out: first ask wakes at once.
        let second = rounds.ask(for: kept())
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(firstTook.yet, "superseded ask did not release immediately")
        let firstResult = await firstTask.value
        XCTAssertNil(firstResult)

        let secondTask = Task { @MainActor in await rounds.take(second) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        rounds.answered([answer()], to: asks(round))
        let secondResult = await secondTask.value
        XCTAssertEqual(secondResult, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))

        // Even when an answer is already held with no round out, a superseded
        // ask takes nothing and leaves the held answer for the newest ask.
        let round2 = rounds.begin(for: her)
        rounds.answered([answer()], to: asks(round2))
        let staleAsk = rounds.ask(for: kept())
        let activeAsk = rounds.ask(for: kept())
        let staleResult = await rounds.take(staleAsk)
        XCTAssertNil(staleResult, "superseded ask took a held answer")
        let activeResult = await rounds.take(activeAsk)
        XCTAssertEqual(activeResult, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
    }

    /// Finding 3: when a newer round for the same person settles while an
    /// older round is still out, waiting and new takes go on immediately
    /// without waiting for the superseded older round.
    func testANewerRoundSettlingReleasesWaitersWithoutWaitingForAnOlderRound() async {
        let rounds = NuxProfileRounds()
        let older = rounds.begin(for: her)
        let newer = rounds.begin(for: her)
        let ask = rounds.ask(for: kept(her, "e1"))
        let took = Took()
        let taking = Task { @MainActor in
            let held = await rounds.take(ask)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet, "the ask did not wait for the newer round")

        rounds.answered([answer("e1"), answer("e2")], to: asks(newer))
        try? await Task.sleep(nanoseconds: 100_000_000)
        if !took.yet {
            taking.cancel()
            XCTFail("waiter stayed blocked on the superseded older round after the newer round settled")
            _ = await taking.value
            return
        }
        let taken = await taking.value
        XCTAssertEqual(taken, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))

        // A fresh ask started after the newer round settled also proceeds
        // immediately without blocking on the stalled older round.
        let secondTook = Took()
        let secondAsk = rounds.ask(for: kept(her, "e2"))
        let secondTask = Task { @MainActor in
            let held = await rounds.take(secondAsk)
            secondTook.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        if !secondTook.yet {
            secondTask.cancel()
            XCTFail("new take blocked on superseded older round")
            _ = await secondTask.value
            return
        }
        let secondTaken = await secondTask.value
        XCTAssertEqual(secondTaken, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))

        // When the stalled older round eventually settles, it holds nothing.
        rounds.answered([answer("late")], to: asks(older))
        let late = await rounds.take(rounds.ask(for: kept(her, "late")))
        XCTAssertNil(late)
    }

    /// Finding 4: an older round settling after a newer round begins must not
    /// hold answers that survive the newer round's empty settlement.
    func testAnOlderRoundSettlingAfterANewerRoundBeginsCannotSurviveItsEmptySettlement() async {
        let rounds = NuxProfileRounds()
        let older = rounds.begin(for: her)
        let newer = rounds.begin(for: her)
        rounds.answered([answer()], to: asks(older))
        rounds.answered([], to: asks(newer))
        let taken = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(taken, "superseded round's answer survived the newer round's empty settlement")
    }

    /// Changing the person on the device mid-round retires the departing
    /// person's live round and releases their waiters immediately, while
    /// preserving the arriving person's live round and waiters.
    func testChangingPersonMidRoundRetiresDepartingRoundAndKeepsArrivingPerson() async {
        let rounds = NuxProfileRounds()
        let herRound = rounds.begin(for: her)
        let hisRound = rounds.begin(for: him)
        let herAsk = rounds.ask(for: kept(her, "e"))
        let hisAsk = rounds.ask(for: kept(him, "e"))
        let herTook = Took()
        let hisTook = Took()
        let herTask = Task { @MainActor in
            let held = await rounds.take(herAsk)
            herTook.yet = true
            return held
        }
        let hisTask = Task { @MainActor in
            let held = await rounds.take(hisAsk)
            hisTook.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(herTook.yet)
        XCTAssertFalse(hisTook.yet)

        rounds.keepOnly(him)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(herTook.yet, "departing person's waiter stayed blocked after person change")
        XCTAssertFalse(hisTook.yet, "arriving person's waiter was released early")
        let herResult = await herTask.value
        XCTAssertNil(herResult)

        // Departing person's round settling late holds nothing.
        rounds.answered([answer("e")], to: asks(herRound, her))
        let herLate = await rounds.take(rounds.ask(for: kept(her, "e")))
        XCTAssertNil(herLate, "departing person's retired round held an answer")

        // Arriving person's round settles normally.
        rounds.answered([answer("e")], to: asks(hisRound, him))
        let hisResult = await hisTask.value
        XCTAssertEqual(hisResult, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
    }

    /// A sign-out or clear mid-round retires the live round, releases waiters
    /// immediately with nothing, and ignores the retired round's late reply.
    func testClearingProfilesMidRoundRetiresLiveRoundAndIgnoresLateReply() async {
        let rounds = NuxProfileRounds()
        let round = rounds.begin(for: her)
        let ask = rounds.ask(for: kept())
        let took = Took()
        let waiting = Task { @MainActor in
            let held = await rounds.take(ask)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet)

        rounds.dropAll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(took.yet, "dropAll did not release waiting ask")
        let result = await waiting.value
        XCTAssertNil(result)

        rounds.answered([answer()], to: asks(round))
        let afterLate = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(afterLate, "round retired by dropAll held an answer")
    }

    /// A round that fails or returns 304 settles with empty answers, dropping
    /// any prior held answers for that person and releasing waiting asks with
    /// nothing.
    func testAFailedOrNotModifiedRoundClearsPriorHeldAnswersAndReleasesWaiters() async {
        let rounds = NuxProfileRounds()
        let first = rounds.begin(for: her)
        rounds.answered([answer()], to: asks(first))

        let second = rounds.begin(for: her)
        let ask = rounds.ask(for: kept())
        let took = Took()
        let waiting = Task { @MainActor in
            let held = await rounds.take(ask)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet)

        rounds.answered([], to: asks(second))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(took.yet, "empty settlement did not release waiter")
        let result = await waiting.value
        XCTAssertNil(result)
        let followUp = await rounds.take(rounds.ask(for: kept()))
        XCTAssertNil(followUp)
    }

    /// Several kept Experiences for the same person wait on one round and
    /// each takes its own answer; superseding an ask for one Experience does
    /// not release or affect another Experience's waiting ask.
    func testSeveralKeptExperiencesEachTakeTheirOwnAnswerIndependently() async {
        let rounds = NuxProfileRounds()
        let round1 = rounds.begin(for: her)
        let ask1a = rounds.ask(for: kept(her, "e1"))
        let ask2 = rounds.ask(for: kept(her, "e2"))
        let took1a = Took()
        let took2 = Took()
        let task1a = Task { @MainActor in
            let held = await rounds.take(ask1a)
            took1a.yet = true
            return held
        }
        let task2 = Task { @MainActor in
            let held = await rounds.take(ask2)
            took2.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took1a.yet)
        XCTAssertFalse(took2.yet)

        // Superseding e1's ask releases only e1's old ask, not e2's.
        let ask1b = rounds.ask(for: kept(her, "e1"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(took1a.yet, "superseded e1 ask did not release")
        XCTAssertFalse(took2.yet, "superseding e1 released e2's ask")
        let result1a = await task1a.value
        XCTAssertNil(result1a)

        let task1b = Task { @MainActor in await rounds.take(ask1b) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let body2 = Data([0x4e, 0x55, 0x58, 0x43, 0x04, 0x03, 0x01])
        rounds.answered([
            answer("e1"),
            NuxProfileAnswer(experienceId: "e2", planSha256: plan, body: body2),
        ], to: asks(round1))

        let result1b = await task1b.value
        let result2 = await task2.value
        XCTAssertEqual(result1b, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
        XCTAssertEqual(result2, NuxProfileRounds.Held(planSha256: plan, body: body2, sent: nil))

        // When a round answers only one of two Experiences, the other wakes
        // with nothing and does not receive the first Experience's answer.
        let round2 = rounds.begin(for: her)
        let next1 = rounds.ask(for: kept(her, "e1"))
        let next2 = rounds.ask(for: kept(her, "e2"))
        let nextTask1 = Task { @MainActor in await rounds.take(next1) }
        let nextTask2 = Task { @MainActor in await rounds.take(next2) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        rounds.answered([answer("e1")], to: asks(round2))
        let nextResult1 = await nextTask1.value
        let nextResult2 = await nextTask2.value
        XCTAssertEqual(nextResult1, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
        XCTAssertNil(nextResult2)
    }

    /// A waiter canceled mid-wait resumes immediately with nothing while the
    /// round is still out, and never consumes the held answer when the round
    /// settles.
    func testAWaiterCanceledMidWaitResumesWithNothingAndLeavesTheAnswerHeld() async {
        let rounds = NuxProfileRounds()
        let round = rounds.begin(for: her)
        let ask1 = rounds.ask(for: kept())
        let took = Took()
        let canceledTask = Task { @MainActor in
            let held = await rounds.take(ask1)
            took.yet = true
            return held
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(took.yet)

        canceledTask.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(took.yet, "canceled waiter stayed blocked until round settled")
        let canceledResult = await canceledTask.value
        XCTAssertNil(canceledResult)

        // When the round settles, the answer is still available for the next ask.
        rounds.answered([answer()], to: asks(round))
        let taken = await rounds.take(rounds.ask(for: kept()))
        XCTAssertEqual(taken, NuxProfileRounds.Held(planSha256: plan, body: body, sent: nil))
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
    /// `ask-holding-copy`: an ask with a copy (id 7, generation 2, entry 1;
    /// `what_a_device_asks_with_is_these_bytes` in `nux-conversation`, v3).
    static let askHoldingCopy = hex("4e555843060300010700000000000000020000000101000000")
    /// `ask-holding-none` at conversation version 4.
    static let askHoldingNoneV4 = hex("4e55584306040000")
    /// `ask-holding-copy` at conversation version 4.
    static let askHoldingCopyV4 = hex("4e555843060400010700000000000000020000000101000000")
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

        /// A report's number: the eight bytes after its header.
        var number: UInt64? {
            guard kind == .report, body.count >= 15 else { return nil }
            return body.dropFirst(7).prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
    }

    private(set) var heard: [Heard] = []
    private let askAnswer: Data
    private var takesReports = true

    init(askAnswer: Data = Vectors.answerCurrent) {
        self.askAnswer = askAnswer
    }

    var kinds: [NuxRequest.Kind] { heard.map(\.kind) }
    var asks: [Heard] { heard.filter { $0.kind == .askIfCurrent } }
    var reports: [Heard] { heard.filter { $0.kind == .report } }

    /// Answer no report from now: each stays for the next post.
    func leaveReportsUntaken() { takesReports = false }

    /// Answer reports again from now.
    func takeReportsAgain() { takesReports = true }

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
