#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import Nuxie
import PrimerMachine
import PrimerMachineTestSupport
import NuxieRuntime

/// Server-placed calls (`PrimerMachineEdge.perform` and `primer_machine_call_arrival`
/// / `primer_machine_asked`). Oracles:
/// - `primer_machine.h` (THE DEVICE AND THE SERVER item 5, `primer_machine_call_arrival`,
///   `primer_machine_asked`, `PRIMER_MACHINE_ASKED_*`).
/// - `nux-conversation/src/bytes.rs` (`CONVERSATION_VERSION = 5`, `Kind::Asked = 5`,
///   `Kind::CallArrival = 9`, `encode_asked`, `encode_call_arrival`).
/// - `nux-wire/src/codes.rs` (`reply::VALUE = 1`) and `nux-plan/src/bytes/value.rs`
///   (`tag::TEXT = 3`).
/// - `specs/experience-machine.md` (offline failure without a connection).
final class ServerCallOfflineEdgeTests: XCTestCase {
    /// The parent machine harness's `offline_failure()`.
    private static let offline = PrimerMachineFailure(
        code: .offline, reason: "offline", message: "You're offline. Try again when you're connected.")

    /// Conversation v5 `Asked::Wait` (`PRMC`, kind 5, version 5, tag 2).
    private static let askedWaits = Data([0x50, 0x52, 0x4d, 0x43, 0x05, 0x05, 0x00, 0x02])
    /// Conversation v5 `Asked::Offline` (`PRMC`, kind 5, version 5, tag 3).
    private static let askedOffline = Data([0x50, 0x52, 0x4d, 0x43, 0x05, 0x05, 0x00, 0x03])

    /// Conversation v5 `Asked::Reply(Reply::Value([Value::Text(id)]))` for
    /// `shape Booking { id: string }`.
    private static func askedBookingReply(id: String) -> Data {
        var bytes = Data([0x50, 0x52, 0x4d, 0x43, 0x05, 0x05, 0x00, 0x01, 0x01])
        var fieldCount = UInt32(1).littleEndian
        bytes.append(Data(bytes: &fieldCount, count: 4))
        bytes.append(0x03) // value::tag::TEXT
        let utf8 = Data(id.utf8)
        var length = UInt32(utf8.count).littleEndian
        bytes.append(Data(bytes: &length, count: 4))
        bytes.append(utf8)
        return bytes
    }

    /// Without a server connection (`serverCall == nil`), a `server` send into
    /// a mutation is answered `offline` at once and the failure branch runs.
    func testAServerSendIntoAMutationIsAnsweredOfflineAndTheFailureBranchRuns() async throws {
        let run = try Counter(plan: Self.booking)
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "offline-booking")

            let log = await run.edge.log
            let calls = log.compactMap { entry -> PrimerMachineCall? in
                if case .call(let call) = entry { return call }
                return nil
            }
            XCTAssertEqual(calls.map(\.externName), ["book"], "\(log)")
            XCTAssertEqual(calls.map(\.place), [.server], "\(log)")
            let replies = log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            XCTAssertEqual(replies, [.failure(Self.offline)], "\(log)")
            let bookedId = try await run.edge.slot("booked_id")
            XCTAssertEqual(bookedId, .text(""))
            let cutOff = try await run.edge.slot("cut_off")
            XCTAssertEqual(cutOff, .bool(true), "the failure branch did not see the offline code")
            let reason = try await run.edge.slot("reason")
            XCTAssertEqual(reason, .text(Self.offline.reason))
            let message = try await run.edge.slot("message")
            XCTAssertEqual(message, .text(Self.offline.message))
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            let open = try await run.edge.recordOpen()
            XCTAssertTrue(open, "the record ended on the failure")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// With a server connection answering `call_arrival` with `Asked::Reply`,
    /// the edge posts the `primer_machine_call_arrival` bytes (conversation v5,
    /// kind 9) and settles the call with that value.
    func testAServerSendPostedAsCallArrivalAndAnsweredWithReplySettlesWithThatValue() async throws {
        let posted = RecordedArrivals()
        let run = try Counter(plan: Self.booking) { call, body in
            await posted.record(call: call, body: body)
            return .answer(Self.askedBookingReply(id: "bk_42"))
        }
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "reply-booking-deliver")
            let settled = try await run.frame(after: [], name: "reply-booking-drawn")

            let arrivals = await posted.all
            XCTAssertEqual(arrivals.count, 1)
            let arrival = try XCTUnwrap(arrivals.first)
            // Kind 9, conversation version 5 header ("PRMC", 9, 5 LE).
            XCTAssertEqual(arrival.body.prefix(7), Data([0x50, 0x52, 0x4d, 0x43, 0x09, 0x05, 0x00]))
            XCTAssertGreaterThan(arrival.body.count, 35)

            let bookedId = try await run.edge.slot("booked_id")
            let cutOff = try await run.edge.slot("cut_off")
            XCTAssertEqual(bookedId, .text("bk_42"))
            XCTAssertEqual(cutOff, .bool(false))
            XCTAssertTrue(settled.text.contains("Booked bk_42"), "drawn frame: \(settled.text)")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            let open = try await run.edge.recordOpen()
            XCTAssertTrue(open)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// `Asked::Offline` or a post outcome that proves a refusal (`.refused`,
    /// `.faulted`, `.notCurrent`) each settle the call with today's `offline`
    /// failure and run the failure branch. `.later` is not in this list: it
    /// does not prove a refusal and keeps the call out (`PrimerReply.later`).
    func testAServerSendAnsweredOfflineOrRefusedOrDisconnectedSettlesOffline() async throws {
        let cases: [(name: String, reply: PrimerReply)] = [
            ("asked-offline", .answer(Self.askedOffline)),
            ("post-refused", .refused("nux.device_refused")),
            ("post-faulted", .faulted("nux.bad_request")),
            ("post-not-current", .notCurrent),
        ]
        for testCase in cases {
            let run = try Counter(plan: Self.booking) { _, _ in testCase.reply }
            do {
                await run.edge.start(event: "opened", now: run.now)
                try await run.layOut()
                await run.edge.storeAnswered()
                _ = try await run.frame(after: [], name: "offline-\(testCase.name)")

                let bookedId = try await run.edge.slot("booked_id")
                let cutOff = try await run.edge.slot("cut_off")
                let reason = try await run.edge.slot("reason")
                let message = try await run.edge.slot("message")
                XCTAssertEqual(bookedId, .text(""), testCase.name)
                XCTAssertEqual(cutOff, .bool(true), testCase.name)
                XCTAssertEqual(reason, .text(Self.offline.reason), testCase.name)
                XCTAssertEqual(message, .text(Self.offline.message), testCase.name)
                let fault = await run.edge.fault
                XCTAssertNil(fault, testCase.name)
                let open = try await run.edge.recordOpen()
                XCTAssertTrue(open, testCase.name)
                try await run.close()
            } catch {
                try? await run.close()
                throw error
            }
        }
    }

    /// `.later` (timeout, disconnect mid-request, 503) does not prove a
    /// refusal (`PrimerReply.later`, `Arrived::Again`): it keeps the call out on
    /// `session.callAsks()` without running the failure branch until a later
    /// delivery settles it.
    func testAServerSendAnsweredLaterKeepsTheCallOutUntilAskedSettlesIt() async throws {
        let posted = RecordedArrivals()
        let run = try Counter(plan: Self.booking) { call, body in
            await posted.record(call: call, body: body)
            return .later("timeout")
        }
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "later-booking")

            let arrivals = await posted.all
            let arrival = try XCTUnwrap(arrivals.first)
            let bookedBefore = try await run.edge.slot("booked_id")
            let cutOffBefore = try await run.edge.slot("cut_off")
            XCTAssertEqual(bookedBefore, .text(""))
            XCTAssertEqual(cutOffBefore, .bool(false), ".later must not run the offline failure branch")
            let asksBefore = try await run.edge.server(now: run.advance()) { session in
                (try session.callAsks(), [])
            }
            XCTAssertEqual(asksBefore.map(\.call), [arrival.call], "call must stay out after .later")

            let answered = try await run.edge.server(now: run.advance()) { session in
                let outcome = try session.asked(arrival.call, answer: Self.askedBookingReply(id: "bk_later_7"),
                                                now: run.now)
                return (outcome.answered, outcome.rows)
            }
            XCTAssertEqual(answered, .replied)
            let afterReply = try await run.frame(after: [], name: "later-booking-settled")
            let bookedAfter = try await run.edge.slot("booked_id")
            let cutOffAfter = try await run.edge.slot("cut_off")
            XCTAssertEqual(bookedAfter, .text("bk_later_7"))
            XCTAssertEqual(cutOffAfter, .bool(false))
            XCTAssertTrue(afterReply.text.contains("Booked bk_later_7"), "drawn frame: \(afterReply.text)")
            let asksAfter = try await run.edge.server(now: run.advance()) { session in
                (try session.callAsks(), [])
            }
            XCTAssertEqual(asksAfter, [], "settled call leaves callAsks")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// `Asked::Wait` leaves the call out on `session.callAsks()` without
    /// failing; delivering `Asked::Reply` later settles the call with that
    /// value.
    func testAServerSendAnsweredWaitLeavesTheCallOutUntilAskedSettlesIt() async throws {
        let posted = RecordedArrivals()
        let run = try Counter(plan: Self.booking) { call, body in
            await posted.record(call: call, body: body)
            return .answer(Self.askedWaits)
        }
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "wait-booking")

            let arrivals = await posted.all
            let arrival = try XCTUnwrap(arrivals.first)
            let bookedBefore = try await run.edge.slot("booked_id")
            let cutOffBefore = try await run.edge.slot("cut_off")
            XCTAssertEqual(bookedBefore, .text(""))
            XCTAssertEqual(cutOffBefore, .bool(false))
            let asksBefore = try await run.edge.server(now: run.advance()) { session in
                (try session.callAsks(), [])
            }
            XCTAssertEqual(asksBefore.map(\.call), [arrival.call], "call must stay out after Asked::Wait")

            let answered = try await run.edge.server(now: run.advance()) { session in
                let outcome = try session.asked(arrival.call, answer: Self.askedBookingReply(id: "bk_wait_99"),
                                                now: run.now)
                return (outcome.answered, outcome.rows)
            }
            XCTAssertEqual(answered, .replied)
            let afterReply = try await run.frame(after: [], name: "wait-booking-settled")
            let bookedAfter = try await run.edge.slot("booked_id")
            let cutOffAfter = try await run.edge.slot("cut_off")
            XCTAssertEqual(bookedAfter, .text("bk_wait_99"))
            XCTAssertEqual(cutOffAfter, .bool(false))
            XCTAssertTrue(afterReply.text.contains("Booked bk_wait_99"), "drawn frame: \(afterReply.text)")
            let asksAfter = try await run.edge.server(now: run.advance()) { session in
                (try session.callAsks(), [])
            }
            XCTAssertEqual(asksAfter, [], "settled call leaves callAsks")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// A prepared read of a `server` source, with no answer held at the
    /// start, has no arrival bytes and is answered `offline` even when a server
    /// call connection is wired. The read shows its enum's first case, and the
    /// Experience can still end normally.
    func testAPreparedServerReadWithNoHeldAnswerIsAnsweredOfflineAndTheExperienceCanEnd() async throws {
        let posted = RecordedArrivals()
        let run = try Counter(plan: Self.headlines) { call, body in
            await posted.record(call: call, body: body)
            return .answer(Self.askedWaits)
        }
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            let first = try await run.frame(after: [], name: "offline-headline")

            let arrivals = await posted.all
            XCTAssertEqual(arrivals.count, 0, "a server source read must not post call_arrival")
            let log = await run.edge.log
            let calls = log.compactMap { entry -> PrimerMachineCall? in
                if case .call(let call) = entry { return call }
                return nil
            }
            XCTAssertEqual(calls.map(\.externName), ["assigned"], "\(log)")
            XCTAssertEqual(calls.map(\.place), [.server], "\(log)")
            let replies = log.compactMap { entry -> PrimerMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            XCTAssertEqual(replies, [.failure(Self.offline)], "\(log)")
            XCTAssertTrue(first.text.contains("Ten quiet minutes."),
                          "the read does not show its first case, calm: \(first.text)")

            // The page leaves with the press, so the frame is stepped on
            // the edge itself; nothing is left to read back.
            let close = try first.center(of: "Close")
            let before = await run.edge.log.count
            let touched = await run.edge.shown
            _ = await run.edge.frame(pointers: run.tap(at: close), on: touched,
                                     elapsedSeconds: CounterDriverEdgeTests.tick, now: run.advance())
            let after = await Array(run.edge.log.dropFirst(before))
            XCTAssertTrue(after.contains(.end(reason: .finished, fault: nil)), "the record did not end: \(after)")
            let open = try await run.edge.recordOpen()
            XCTAssertFalse(open, "the read's ask kept the record open")
            let fault = await run.edge.fault
            XCTAssertNil(fault)
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    /// `PrimerServerCallAttempts` is the one state machine deciding whether a
    /// server call may settle offline or must stay out across concurrent and
    /// sequential attempts (`postCallArrival` and `askAboutCallsNow`).
    func testServerCallAttemptsStateMachineProtectsUncertainAndInFlightAttempts() {
        let call = PrimerMachineCallID(record: 1, generation: 0, counter: 1)

        // Single attempt refused -> settles offline.
        do {
            var attempts = PrimerServerCallAttempts()
            XCTAssertEqual(attempts.notPosted(for: call), .offline)
            attempts.beginAttempt(for: call)
            let decision = attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true)
            XCTAssertEqual(decision, .offline)
            XCTAssertEqual(attempts.nextRequestKind(for: call), .callArrival)
        }

        // Walk repost returns `.keepOut` (`.later`), then edge post returns
        // `.offline` (`.refused`): must stay `.keepOut` and repost `call_arrival`.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call) // edge post
            attempts.beginAttempt(for: call) // walk repost
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .keepOut, wasArrival: true), .keepOut)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .keepOut, inFlight: 1))
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .keepOut)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .keepOut, inFlight: 0))
            XCTAssertEqual(attempts.nextRequestKind(for: call), .callArrival)
            XCTAssertEqual(attempts.notPosted(for: call), .keepOut)
        }

        // Two attempts in flight: first returns `.offline` while second is out
        // -> must stay `.keepOut`; if second also returns `.offline` -> settles `.offline`.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .keepOut)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .unproven, inFlight: 1, sawOfflineRefusal: true))
            XCTAssertEqual(attempts.notPosted(for: call), .keepOut)
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .offline)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .unproven, inFlight: 0))
        }

        // Abandoned in-flight attempt moves `.unproven` -> `.keepOut` so a later
        // refusal cannot settle offline.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.abandonAttempt(for: call)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .keepOut, inFlight: 0))
            attempts.beginAttempt(for: call)
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .keepOut)
        }

        // Arrival `.answer` moves to `.answered` (`ask_about_call` next) and
        // settling while another attempt is in flight returns `.handled` for the
        // late reply and then prunes the entry.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            XCTAssertEqual(attempts.nextRequestKind(for: call), .askAboutCall)
            attempts.settled(call)
            XCTAssertTrue(attempts.isSettled(call))
            XCTAssertEqual(attempts.count, 1)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .handled
            )
            XCTAssertEqual(attempts.count, 0)
            XCTAssertFalse(attempts.isSettled(call))
        }
    }

    /// Settled entries are kept only as tombstones while attempts remain in
    /// flight: settling with `inFlight == 0` prunes immediately, every late
    /// outcome (`.answer`, `.keepOut`, `.offline`) on a settled call returns
    /// `.handled` without triggering redelivery or offline settlement, and the
    /// last finish or abandon prunes the tombstone.
    func testServerCallAttemptsPrunesSettledEntriesAndReturnsHandledForLateOutcomes() {
        let call = PrimerMachineCallID(record: 2, generation: 0, counter: 1)

        // Settling with `inFlight == 0` leaves zero tombstones.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.settled(call)
            XCTAssertEqual(attempts.count, 0)

            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            XCTAssertEqual(attempts.count, 1)
            attempts.settled(call)
            XCTAssertEqual(attempts.count, 0, "settling with inFlight == 0 must prune immediately")
            XCTAssertFalse(attempts.isSettled(call))
        }

        // Settling while 3 attempts remain in flight: `.answer`, `.keepOut`,
        // and `.offline` all return `.handled` and the last one prunes.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            attempts.settled(call)
            XCTAssertEqual(attempts.count, 1)
            XCTAssertTrue(attempts.isSettled(call))

            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .handled
            )
            XCTAssertEqual(attempts.count, 1)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .keepOut, wasArrival: true),
                .handled
            )
            XCTAssertEqual(attempts.count, 1)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true),
                .handled
            )
            XCTAssertEqual(attempts.count, 0, "last late finish must prune the settled tombstone")
            XCTAssertFalse(attempts.isSettled(call))
        }

        // Abandoning the last in-flight attempt of a settled call also prunes.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            attempts.settled(call)
            XCTAssertEqual(attempts.count, 1)
            attempts.abandonAttempt(for: call)
            XCTAssertEqual(attempts.count, 0, "abandoning the last in-flight attempt must prune the tombstone")
            XCTAssertFalse(attempts.isSettled(call))
        }

        // Single proven offline refusal and `reopen` with `inFlight == 0` leave
        // no stale `.unproven` entry behind.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .offline)
            XCTAssertEqual(attempts.count, 0)

            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            XCTAssertEqual(attempts.count, 1)
            attempts.reopen(call)
            XCTAssertEqual(attempts.count, 0)
        }
    }

    /// Reserving an attempt before awaiting `session.callArrival(for:)` keeps a
    /// `.settled` tombstone across the await so promoting after settlement
    /// returns `false` and prunes without resurrecting the call, while a
    /// reservation neither blocks `.offline` on an in-flight post nor moves
    /// `.unproven` to `.keepOut` if cancelled.
    func testServerCallAttemptsReservationPreventsResurrectionAcrossSettlement() {
        let call = PrimerMachineCallID(record: 3, generation: 0, counter: 1)

        // Settling during a reservation (with `inFlight == 0`) retains a
        // `.settled` tombstone until `promoteReservation` declines and prunes.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            attempts.reserveAttempt(for: call)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .answered, inFlight: 0, preparing: 1))
            attempts.settled(call)
            XCTAssertTrue(attempts.isSettled(call))
            XCTAssertEqual(attempts.count, 1)
            XCTAssertFalse(
                attempts.promoteReservation(for: call),
                "promoting after settlement during reservation must decline posting"
            )
            XCTAssertEqual(attempts.count, 0, "declined promotion must prune the tombstone")
            XCTAssertFalse(attempts.isSettled(call))
        }

        // Cancelling a reservation (`callArrival` returned nil or threw) prunes
        // without promoting `.unproven` to `.keepOut`.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.reserveAttempt(for: call)
            XCTAssertEqual(attempts.count, 1)
            attempts.cancelReservation(for: call)
            XCTAssertEqual(attempts.count, 0)
            XCTAssertEqual(attempts.entry(for: call), .init(state: .unproven, inFlight: 0, preparing: 0))
            XCTAssertEqual(attempts.notPosted(for: call), .offline)
        }

        // A reservation (`preparing == 1`) has not posted over the wire, so it
        // must not block a proven `.offline` refusal on a real in-flight post;
        // once that offline delivery settles the call, promoting the
        // reservation declines and prunes to zero entries.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.beginAttempt(for: call)
            attempts.reserveAttempt(for: call)
            XCTAssertEqual(attempts.finishAttempt(for: call, outcome: .offline, wasArrival: true), .offline)
            XCTAssertEqual(attempts.count, 1)
            attempts.settled(call)
            XCTAssertTrue(attempts.isSettled(call))
            XCTAssertFalse(attempts.promoteReservation(for: call))
            XCTAssertEqual(attempts.count, 0)
        }

        // Normal promotion moves `preparing` -> `inFlight` and settles cleanly.
        do {
            var attempts = PrimerServerCallAttempts()
            attempts.reserveAttempt(for: call)
            XCTAssertTrue(attempts.promoteReservation(for: call))
            XCTAssertEqual(attempts.entry(for: call), .init(state: .unproven, inFlight: 1, preparing: 0))
            XCTAssertEqual(
                attempts.finishAttempt(for: call, outcome: .answer(Self.askedWaits), wasArrival: true),
                .answer(Self.askedWaits)
            )
            attempts.settled(call)
            XCTAssertEqual(attempts.count, 0)
        }
    }

    /// `PrimerCallDeliveryGate` atomically guards delivery-point offline
    /// eligibility, `Asked::Offline` reopening under refusal, and monotonic
    /// `recordEpoch` invalidation across record close/renewal.
    func testDeliveryGateRevalidatesOfflineEligibilityAndRecordEpochAtomically() {
        let call = PrimerMachineCallID(record: 4, generation: 0, counter: 1)

        // P2 #1: a queued `handInOffline` rechecks `canDeliverOffline` at
        // delivery; if a walk promotes an attempt (`inFlight == 1`) or records
        // `.keepOut` / `.answered` meanwhile, delivery is rejected atomically.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.canDeliverOffline(call: call, epoch: epoch))

            XCTAssertTrue(gate.reserveAttempt(for: call, epoch: epoch))
            // Un-posted reservation does not block proven offline delivery yet.
            XCTAssertTrue(gate.canDeliverOffline(call: call, epoch: epoch))
            // Once promoted to in-flight, queued offline delivery must abort.
            XCTAssertTrue(gate.promoteReservation(for: call, epoch: epoch))
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: epoch))

            // Even after that attempt finishes `.keepOut` (`inFlight == 0`),
            // offline delivery stays blocked.
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .keepOut, wasArrival: true, epoch: epoch),
                .keepOut
            )
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: epoch))
        }

        // P2 #2: reopening `.answered` -> `.unproven` BEFORE `handInOffline`
        // makes `notPosted == .offline` even while `standing == .asking`, so a
        // refused launch retains the call in `refusedOfflinePending` and
        // delivers once `standing` returns to `.settled`.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .answer(Self.askedOffline), wasArrival: true, epoch: epoch),
                .answer(Self.askedOffline)
            )
            XCTAssertEqual(gate.notPosted(for: call, epoch: epoch), .keepOut)
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: epoch))

            gate.reopen(call, epoch: epoch)
            gate.standing = .asking
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: epoch), "must drop while .asking")
            XCTAssertEqual(
                gate.notPosted(for: call, epoch: epoch),
                .offline,
                "reopened call must qualify for refusedOfflinePending while .asking"
            )
            gate.standing = .settled
            XCTAssertTrue(gate.canDeliverOffline(call: call, epoch: epoch))
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
        }

        // P2 #3: `resetForNewEpoch()` invalidates every reservation, delivery
        // predicate, and finish/abandon from the older epoch without leaking
        // any entry into the new epoch.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let oldEpoch = gate.recordEpoch
            XCTAssertTrue(gate.reserveAttempt(for: call, epoch: oldEpoch))
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: oldEpoch))
            XCTAssertEqual(gate.trackedAttemptsCount, 1)

            let newEpoch = gate.resetForNewEpoch()
            XCTAssertGreaterThan(newEpoch, oldEpoch)
            XCTAssertEqual(gate.trackedAttemptsCount, 0)

            XCTAssertFalse(gate.promoteReservation(for: call, epoch: oldEpoch))
            XCTAssertFalse(gate.canDeliverAsked(epoch: oldEpoch))
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: oldEpoch))
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .keepOut, wasArrival: true, epoch: oldEpoch),
                .handled
            )
            gate.abandonAttempt(for: call, epoch: oldEpoch)
            XCTAssertEqual(gate.trackedAttemptsCount, 0, "stale epoch operations must never leak entries")
            XCTAssertTrue(gate.canDeliverAsked(epoch: newEpoch))
            XCTAssertTrue(gate.canDeliverOffline(call: call, epoch: newEpoch))
        }
    }

    /// `claimOfflineDelivery` atomically checks eligibility and marks the call
    /// `.settled` under the gate lock so a waiting `promoteReservation` cannot
    /// race past `session.reply` to post `call_arrival`, while
    /// `cancelUnstartedAttempt` releases an un-sent in-flight slot without
    /// promoting `.unproven` to `.keepOut`.
    func testClaimOfflineDeliveryAtomicallyBlocksConcurrentPromoteReservationAndCancelUnstartedPrunes() {
        let call = PrimerMachineCallID(record: 5, generation: 0, counter: 1)

        // P2 #1: offline claim wins while `preparing == 1` -> marks `.settled`
        // tombstone atomically; concurrent `promoteReservation` sees `.settled`,
        // returns `false`, and prunes to zero entries.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.reserveAttempt(for: call, epoch: epoch))
            XCTAssertTrue(gate.claimOfflineDelivery(for: call, epoch: epoch))
            XCTAssertTrue(gate.isSettled(call, epoch: epoch))
            XCTAssertEqual(gate.trackedAttemptsCount, 1)
            XCTAssertFalse(
                gate.promoteReservation(for: call, epoch: epoch),
                "promoteReservation after atomic claimOfflineDelivery must decline posting"
            )
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
            XCTAssertFalse(gate.isSettled(call, epoch: epoch))
        }

        // Inverse: if `promoteReservation` wins first (`inFlight == 1`),
        // `claimOfflineDelivery` returns `false` without mutating state.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.reserveAttempt(for: call, epoch: epoch))
            XCTAssertTrue(gate.promoteReservation(for: call, epoch: epoch))
            XCTAssertFalse(gate.claimOfflineDelivery(for: call, epoch: epoch))
            XCTAssertFalse(gate.isSettled(call, epoch: epoch))
            XCTAssertEqual(gate.trackedAttemptsCount, 1)
        }

        // P2 #2: `cancelUnstartedAttempt` releases an un-sent in-flight slot
        // without marking `.keepOut`, and ignores stale epochs.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            XCTAssertEqual(gate.trackedAttemptsCount, 1)
            gate.cancelUnstartedAttempt(for: call, epoch: epoch)
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
            XCTAssertEqual(gate.notPosted(for: call, epoch: epoch), .offline)

            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            let nextEpoch = gate.resetForNewEpoch()
            XCTAssertFalse(gate.isCurrent(epoch: epoch))
            XCTAssertTrue(gate.isCurrent(epoch: nextEpoch))
            gate.cancelUnstartedAttempt(for: call, epoch: epoch)
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
        }
    }

    /// When attempt A proves an offline refusal while attempt B is still in
    /// flight (`inFlight == 2` -> `1`), cancelling B before it ever sends
    /// (`cancelUnstartedAttempt`) returns `.offline` so `postCallArrival`
    /// settles the call offline instead of stranding it; if B actually sent
    /// and returned `.keepOut` or was abandoned mid-flight, it stays `.keepOut`.
    func testCancelUnstartedAttemptSettlesOfflineWhenConcurrentAttemptAlreadyProvedRefusal() {
        let call = PrimerMachineCallID(record: 6, generation: 0, counter: 1)

        // Exact round-7 P2: A proves refusal while B is in flight, then B is
        // cancelled before sending (`skippedBeforeSend`) -> returns `.offline`
        // and prunes, allowing `claimOfflineDelivery` to settle the call.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch)) // A (walk)
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch)) // B (edge post)
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .offline, wasArrival: true, epoch: epoch),
                .keepOut
            )
            XCTAssertEqual(
                gate.cancelUnstartedAttempt(for: call, epoch: epoch),
                .offline,
                "cancelling the last unstarted attempt after a proven refusal must return .offline"
            )
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
            XCTAssertTrue(gate.claimOfflineDelivery(for: call, epoch: epoch))
        }

        // Symmetric safety: A proves refusal while B is in flight, and B
        // actually sent and returns `.keepOut` (or is abandoned mid-flight) ->
        // stays `.keepOut` and blocks offline delivery.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .offline, wasArrival: true, epoch: epoch),
                .keepOut
            )
            XCTAssertEqual(
                gate.finishAttempt(for: call, outcome: .keepOut, wasArrival: true, epoch: epoch),
                .keepOut
            )
            XCTAssertFalse(gate.canDeliverOffline(call: call, epoch: epoch))
        }

        // Sole unstarted attempt cancelled without any prior refusal -> returns
        // `.keepOut` (does not settle offline) and prunes cleanly.
        do {
            let gate = PrimerCallDeliveryGate()
            gate.standing = .settled
            let epoch = gate.recordEpoch
            XCTAssertTrue(gate.beginAttempt(for: call, epoch: epoch))
            XCTAssertEqual(gate.cancelUnstartedAttempt(for: call, epoch: epoch), .keepOut)
            XCTAssertEqual(gate.trackedAttemptsCount, 0)
        }
    }

    /// `PrimerMachineEdge.server(now:when:_:)` evaluates `when` inside the
    /// edge's turn right before calling the session: if admission flips to
    /// `false` while waiting for a held turn, neither `session.asked` nor
    /// `session.reply` runs and the call stays out on `session.callAsks()`.
    func testEdgeServerChecksAdmissionInsideTheTurnAfterWaitingForAHeldTurn() async throws {
        let posted = RecordedArrivals()
        let run = try Counter(plan: Self.booking) { call, body in
            await posted.record(call: call, body: body)
            return .later("timeout")
        }
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "edge-admit-setup")

            let arrivals = await posted.all
            let arrival = try XCTUnwrap(arrivals.first)
            let gate = TurnGate()
            let admitted = AtomicFlag(true)
            let holder = Task { await run.edge.holdingTurn { await gate.wait() } }
            defer { gate.open() }
            while !gate.isHolding { await Task.yield() }

            // Queue both an `asked` delivery and an `offline` delivery while
            // the edge turn is held, then flip admission to `false` before
            // opening the turn gate.
            let deliveryNow = run.advance()
            let askedTask = Task {
                try await run.edge.server(now: deliveryNow, when: { admitted.value }) { session in
                    let outcome = try session.asked(
                        arrival.call,
                        answer: Self.askedBookingReply(id: "bk_should_drop"),
                        now: deliveryNow
                    )
                    return (outcome.answered, outcome.rows)
                }
            }
            let offlineTask = Task {
                try await run.edge.server(now: deliveryNow, when: { admitted.value }) { session in
                    ((), try session.reply(arrival.call, .failure(Self.offline), now: deliveryNow))
                }
            }
            // Wait until both tasks are enqueued on the edge actor, then drop admission.
            await Task.yield()
            admitted.value = false
            gate.open()
            await holder.value

            let askedResult = try await askedTask.value
            let offlineResult = try await offlineTask.value
            XCTAssertNil(askedResult, "session.asked must not run when admission flipped false before the turn")
            XCTAssertNil(offlineResult, "session.reply must not run when admission flipped false before the turn")

            let booked = try await run.edge.slot("booked_id")
            let cutOff = try await run.edge.slot("cut_off")
            XCTAssertEqual(booked, .text(""))
            XCTAssertEqual(cutOff, .bool(false))
            let asks = try await run.edge.server(now: run.advance()) { session in (try session.callAsks(), []) }
            XCTAssertEqual(asks.map(\.call), [arrival.call], "call must remain out after dropped deliveries")
            try await run.close()
        } catch {
            try? await run.close()
            throw error
        }
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag: Bool

        init(_ initial: Bool) { flag = initial }

        var value: Bool {
            get { lock.withLock { flag } }
            set { lock.withLock { flag = newValue } }
        }
    }

    private final class TurnGate: @unchecked Sendable {
        private let lock = NSLock()
        private var holding = false
        private var opened = false
        private var waiting: CheckedContinuation<Void, Never>?

        var isHolding: Bool { lock.withLock { holding } }

        func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow: Bool = lock.withLock {
                    holding = true
                    if opened { return true }
                    waiting = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func open() {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                opened = true
                defer { waiting = nil }
                return waiting
            }
            continuation?.resume()
        }
    }

    private actor RecordedArrivals {
        struct Entry: Equatable {
            let call: PrimerMachineCallID
            let body: Data
        }

        private(set) var all: [Entry] = []

        func record(call: PrimerMachineCallID, body: Data) {
            all.append(Entry(call: call, body: body))
        }
    }

    // MARK: Plans

    /// A page whose start sends `book`, a `server` send with an answer type,
    /// into `booked`. A settled reply runs `confirmed` and records `booked_id`;
    /// a failed send runs the `failed(booked)` task and records its failure.
    private static let booking = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            routes nav
              page "/"

            shape Booking
              id: string

            send server book(email: string): Booking

            event client opened()

            component Booker
              state booked_id = ""
              state cut_off = false
              state reason = ""
              state message = ""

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
                    cut_off = problem.code == "offline"
                    reason = problem.reason
                    message = problem.message
                  case none
                    cut_off = false
                    reason = ""
                    message = ""

              action close
                exit

              view
                for e in stack(nav) key=e.id
                  Page(booked_id=booked_id, missed=failed(booked), message=message, close=close)  presentation="cover"

            component Page
              props
                booked_id: string
                missed: boolean
                message: string
                close: action

              view
                column padding=24 gap=12 background-color=#0d1214
                  text "Booking a call" color=#eef3f1 font-size=24 id="title"
                  if booked_id != ""
                    text `Booked ${booked_id}` color=#9fcdb9 font-size=20 id="booked"
                  if missed
                    text message color=#e8a598 font-size=16 id="missed"
                  button padding=12 press=close id="close"
                    text "Close" color=#8a9794 font-size=16

            """)],
        assets: [], root: "main", app: "app", experience: "booking", version: 1)

    /// A page whose line comes from `assigned`, a prepared read of a
    /// `server` source, and whose "Close" empties the router.
    private static let headlines = PrimerMachinePlanSource(
        files: [PrimerMachineSourceFile(path: "main.pr", text: """
            use assigned from "nuxie/experiments"

            routes nav
              page "/"

            event client opened()

            component Headlines
              resource headline: enum<"calm", "sleep"> = assigned("headline")
              derive line = headline == "calm" ? "Ten quiet minutes." : "Fall asleep."

              on opened
                open

              action open
                nav = push(nav, path("page"))

              action close
                nav = empty(nav)

              view
                for e in stack(nav) key=e.id
                  Page(line=line, close=close)  presentation="cover"

            component Page
              props
                line: string
                close: action

              view
                column padding=24 gap=12 background-color=#0d1214
                  text line color=#eef3f1 font-size=24 id="line"
                  button padding=12 press=close id="close"
                    text "Close" color=#8a9794 font-size=16

            """)],
        assets: [], root: "main", app: "app", experience: "headlines", version: 1)
}
#endif
