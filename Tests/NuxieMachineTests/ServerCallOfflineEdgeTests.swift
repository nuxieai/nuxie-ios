#if os(iOS) && !targetEnvironment(macCatalyst)
import XCTest
import NuxieMachine
import NuxieMachineTestSupport
import NuxieRuntime

/// A call that runs on the server, made by an edge that has no connection
/// to one. `specs/experience-machine.md` says a client makes a `server`
/// call at once and, with no connection, its host replies at once with the
/// `offline` failure (the `call` row of its effects table, and its Sends
/// row). The reply arrives as a store's does and is delivered at a frame's
/// turn. The failure is the parent harness's own, the one its client host
/// gives.
final class ServerCallOfflineEdgeTests: XCTestCase {
    /// The parent machine harness's `offline_failure()`.
    private static let offline = NuxieMachineFailure(
        code: .offline, reason: "offline", message: "You're offline. Try again when you're connected.")

    /// A `server` send into a mutation is answered `offline`: the call is
    /// logged as the server's, its reply is the offline failure, and the
    /// author's failure branch, a task on `failed(booked)`, runs and reads
    /// the failure's code, reason and message. Nothing faults, and the
    /// record stays open.
    func testAServerSendIntoAMutationIsAnsweredOfflineAndTheFailureBranchRuns() async throws {
        let run = try Counter(plan: Self.booking)
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            _ = try await run.frame(after: [], name: "offline-booking")

            let log = await run.edge.log
            let calls = log.compactMap { entry -> NuxieMachineCall? in
                if case .call(let call) = entry { return call }
                return nil
            }
            XCTAssertEqual(calls.map(\.externName), ["book"], "\(log)")
            XCTAssertEqual(calls.map(\.place), [.server], "\(log)")
            let replies = log.compactMap { entry -> NuxieMachineReply? in
                if case .reply(_, let reply) = entry { return reply }
                return nil
            }
            XCTAssertEqual(replies, [.failure(Self.offline)], "\(log)")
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

    /// A prepared read of a `server` source, with no answer held at the
    /// start, is asked, and the ask is answered `offline`. The read then
    /// shows what it holds before any answer, its enum's first case. With
    /// the ask answered, the Experience can still end: the page's "Close"
    /// empties the router, nothing is left owed, and the record ends
    /// normally.
    func testAPreparedServerReadWithNoHeldAnswerIsAnsweredOfflineAndTheExperienceCanEnd() async throws {
        let run = try Counter(plan: Self.headlines)
        do {
            await run.edge.start(event: "opened", now: run.now)
            try await run.layOut()
            await run.edge.storeAnswered()
            let first = try await run.frame(after: [], name: "offline-headline")

            let log = await run.edge.log
            let calls = log.compactMap { entry -> NuxieMachineCall? in
                if case .call(let call) = entry { return call }
                return nil
            }
            XCTAssertEqual(calls.map(\.externName), ["assigned"], "\(log)")
            XCTAssertEqual(calls.map(\.place), [.server], "\(log)")
            let replies = log.compactMap { entry -> NuxieMachineReply? in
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

    // MARK: Plans

    /// A page whose start sends `book`, a `server` send with an answer
    /// type, into `booked`. A failed send runs no `then`; the task on
    /// `failed(booked)` is the failure branch, and keeps what it read.
    private static let booking = NuxieMachinePlanSource(
        files: [NuxieMachineSourceFile(path: "main.nux", text: """
            routes nav
              page "/"

            shape Booking
              id: string

            send server book(email: string): Booking

            event client opened()

            component Booker
              state cut_off = false
              state reason = ""
              state message = ""

              mutation booked: Booking

              on opened
                open

              action open
                nav = push(nav, path("page"))
                send booked = book(email="ana@example.com")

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
                  Page(missed=failed(booked), message=message, close=close)  presentation="cover"

            component Page
              props
                missed: boolean
                message: string
                close: action

              view
                column padding=24 gap=12 background-color=#0d1214
                  text "Booking a call" color=#eef3f1 font-size=24 id="title"
                  if missed
                    text message color=#e8a598 font-size=16 id="missed"
                  button padding=12 press=close id="close"
                    text "Close" color=#8a9794 font-size=16

            """)],
        assets: [], root: "main", app: "app", experience: "booking", version: 1)

    /// A page whose line comes from `assigned`, a prepared read of a
    /// `server` source, and whose "Close" empties the router.
    private static let headlines = NuxieMachinePlanSource(
        files: [NuxieMachineSourceFile(path: "main.nux", text: """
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
