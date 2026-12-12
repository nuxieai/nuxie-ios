#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import XCTest
import PrimerMachine
import PrimerMachineTestSupport

/// The edge hands a delivery's calls to the store in the order of their
/// rows. A call carries no arguments yet (UNIV-6492), so a store that
/// answers by position, as the stand-in answers `product`, is right only if
/// that order is promised.
final class StoreHandOffEdgeTests: XCTestCase {
    /// Five `product` reads, each asked as the start runs: five call rows in
    /// the start's one delivery.
    static func fivePlan() -> PrimerMachinePlanSource {
        let main = """
        use product from "nuxie/store"
        use Shelf from "shelf"

        routes nav
          shelf "/"

        event client opened()

        component Store
          resource first = product(ios="app.first", android="first")
          resource second = product(ios="app.second", android="second")
          resource third = product(ios="app.third", android="third")
          resource fourth = product(ios="app.fourth", android="fourth")
          resource fifth = product(ios="app.fifth", android="fifth")

          on opened
            start

          action start
            nav = push(nav, path("shelf"))

          action close
            exit

          view
            for e in stack(nav) key=e.id
              Shelf(a=first.title, b=second.title, c=third.title, d=fourth.title, e=fifth.title, close=close)  presentation="cover"
        """
        let shelf = """
        component Shelf
          props
            a: string
            b: string
            c: string
            d: string
            e: string
            close: action

          view
            column padding=24 gap=12 background-color=#0d1214
              text a color=#eef3f1 font-size=16
              text b color=#eef3f1 font-size=16
              text c color=#eef3f1 font-size=16
              text d color=#eef3f1 font-size=16
              text e color=#eef3f1 font-size=16
              button padding=12 press=close id="close"
                text "Close" color=#8a9794 font-size=16
        """
        return PrimerMachinePlanSource(
            files: [PrimerMachineSourceFile(path: "main.pr", text: main + "\n"),
                    PrimerMachineSourceFile(path: "shelf.pr", text: shelf + "\n")],
            assets: [], root: "main", app: "app", experience: "shelf", version: 1)
    }

    /// The oracle is the session's own rows: the edge logs each `call` row
    /// as it applies the delivery's rows in order, and the store must have
    /// taken the calls in that order. The store logs a call in its
    /// synchronous entry, so what it logs is the order the edge handed the
    /// calls over, not the order their tasks ran.
    ///
    /// Before the hand-off was synchronous, the edge started each call's
    /// work in a task of its own, holding the edge weakly, so off the
    /// edge's actor, and each task then entered the store's async
    /// `perform`: five such tasks can enter it on five threads in any
    /// order. Fifty starts give that order many chances to differ.
    func testTheStoreTakesADeliverysCallsInRowOrder() async throws {
        for attempt in 1...50 {
            let store = ArrivalStore()
            let edge = try PrimerMachineEdge(plan: Self.fivePlan(), store: store,
                                            bytes: NoFolderFiles(), onReport: { _ in })
            await edge.start(event: "opened", now: 9 * 3_600_000)
            let rows = await edge.log.compactMap { entry -> PrimerMachineCall? in
                if case .call(let call) = entry { return call }
                return nil
            }
            XCTAssertEqual(rows.map(\.externName), Array(repeating: "product", count: 5),
                           "attempt \(attempt): the start asked for five products")
            XCTAssertEqual(store.arrivals.map(\.id), rows.map(\.id),
                           "attempt \(attempt): the store took the calls out of row order")
            await edge.storeAnswered()
            try await edge.close()
        }
    }
}

/// A store that logs each call as the edge hands it over, under its lock,
/// and answers it with the stand-in's answer.
private final class ArrivalStore: PrimerMachineStore, @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [PrimerMachineCall] = []
    private let standIn = PrimerMachineStandInStore()

    var arrivals: [PrimerMachineCall] {
        lock.withLock { taken }
    }

    func perform(_ call: PrimerMachineCall) -> Task<PrimerMachineReply, any Error> {
        lock.withLock { taken.append(call) }
        return standIn.perform(call)
    }
}
#endif
