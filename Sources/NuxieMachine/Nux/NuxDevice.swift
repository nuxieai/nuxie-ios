#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Nuxie
import os
import UIKit

/// One listed Nux Experience on this phone for one person: the session that
/// runs it for the life of the process, what it keeps on disk, and its talks
/// with the server. The host keeps one for each person and listed
/// Experience's plan, made as the Experience opens.
///
/// The session is the device's. While a record runs on it, the record's edge
/// holds it ([`lend(_:to:)`]) and every call the device makes goes through
/// that edge, in its turns, so the rows a call leaves are applied and shown
/// ([`NuxieMachineEdge.server(now:_:)`]); otherwise the device calls it here,
/// on the main actor. A record's edge is lent until it has closed
/// ([`free()`]), so the session is never called from two places.
///
/// After every call that delivers something, and after `reached` and `say`,
/// the session's disk is written again (`nux_machine.h`, THE DEVICE AND THE
/// SERVER, step 1): by the edge after each of its deliveries, and here after
/// each call the device makes ([`keep(_:)`]). Each write that changed the
/// bytes is a step that may have left something unsaid, so the device says
/// it and posts what it said ([`stepped()`]).
///
/// It talks with the server in walks, one at a time, each in the order of
/// the client host's `order.rs` with the header's calls:
///
/// - **Launch** ([`launch()`]): what the device kept was restored as it
///   opened; it asks whether its copy, or none, is current and hands in the
///   answer (`AsksIfCurrent`); says she is here or away (`Opens`,
///   `SaysItIsOpen`, `GivesWhatItKnows`: the session catches up inside
///   `presence`); reaches the server and posts what it says
///   (`SaysWhatIsUnsaid`); takes a copy when it holds none
///   (`HearsFromTheServer`); and asks about each call its copy has out
///   (`AsksAboutCallsOut`). A record waits for the launch's ask to settle
///   ([`asked`]): answered, failed, or not answered within the host's
///   `launchAskWait`, after which it runs on what the phone knows.
/// - **Foreground** ([`presence(here:)`]): the same, from the ask on.
/// - **Reconnect** ([`reconnected()`]): the ask again when no answer was
///   heard since the last one was owed, then the server's part.
/// - **Close** ([`presence(here:)`]): she is away, then it reaches the
///   server and posts what it says, under a background task.
///
/// Each request is one item. A request the server does not answer leaves
/// everything kept, and the walk stops: the same is posted again at the next
/// step, foreground or reconnect. Nothing is retried on a timer.
@MainActor
final class NuxDevice {
    /// Whose it is, which Experience and which plan: the file its disk is
    /// kept in, too.
    let kept: NuxDisk.Kept
    /// The session, made again from what the disk keeps when a fault ended
    /// the one before ([`renewIfEnded()`]).
    private(set) var session: NuxieMachineSession
    private let plan: Data
    private let views: Data
    private let transport: any NuxTransport
    private let disk: NuxDisk
    private let fence = NuxDiskFence()
    /// Whether the person is in the app, as the host last heard.
    private let appHere: @MainActor () -> Bool
    /// The connection and whether the screen is clear, as the host has them
    /// now: what a session made again is told.
    private let worldNow: @MainActor () -> (online: Bool, clear: Bool)
    /// How long a record waits for the launch's ask before it runs anyway.
    private let askWait: TimeInterval
    private let logger = Logger(subsystem: "io.nuxie.sdk", category: "NuxDevice")

    /// Hears the copy the server gave a device that held none: the host
    /// begins a record from it.
    var onCopy: (@MainActor (Data) -> Void)?
    /// Hears that the copy a record ran on was let go: the server heard its
    /// ending, or answered that it is not current.
    var onLetGo: (@MainActor () -> Void)?
    /// Hears that the launch's ask settled.
    var onAsked: (@MainActor () -> Void)?

    /// The edge that holds the session while a record runs on it, and the
    /// record's presenter, until the edge has closed.
    private var edge: NuxieMachineEdge?
    private weak var presenter: NuxieMachineSheetPresenter?
    /// The edge that is closing, until it has.
    private var returning: (edge: NuxieMachineEdge, task: Task<Void, Never>)?
    /// The device's calls on an edge not yet returned, and who waits for
    /// there to be none.
    private var edgeCalls = 0
    private var edgeCallsDrained: [CheckedContinuation<Void, Never>] = []
    /// Each walk asked for and not yet over, by the order it was asked in,
    /// so leaving can cut short the requests they wait on.
    private var walking: [Int: Task<Void, Never>] = [:]
    private var walksAsked = 0
    /// Whether the launch's ask has settled: answered, not asked (a start
    /// it made is still unsaid, or the server refused this device), failed
    /// (no connection fails at once), or not answered within `askWait`.
    /// Only the launch's ask holds a record: once settled it stays so.
    private(set) var asked = false
    /// Whether the device asks again at the next reconnect: no answer heard
    /// since one was owed.
    private var owesAsk = true
    /// The server will not hear this device for this person: nothing more
    /// is sent this launch.
    private var refused = false
    /// The device was let go: nothing more is called or written.
    private(set) var ended = false
    /// The walk under way and the ones waiting, in order.
    private var walks: Task<Void, Never>?
    /// A post after a step waits among them.
    private var postWaiting = false
    /// What the device last told the session itself of the world.
    private var toldWorld: [NuxieMachineWorldWord] = []
    /// Whether the session was last told she is here, or away; none until
    /// it is told.
    private var toldHere: Bool?

    /// The device of `kept` over the plan and views of its publication:
    /// opened, given back what it kept on disk, and told the person's
    /// clock, the connection and whether the screen is clear as they are
    /// now.
    init(kept: NuxDisk.Kept, plan: Data, views: Data, transport: any NuxTransport, disk: NuxDisk,
         askWait: TimeInterval, appHere: @escaping @MainActor () -> Bool,
         worldNow: @escaping @MainActor () -> (online: Bool, clear: Bool)) throws {
        self.kept = kept
        self.plan = plan
        self.views = views
        self.transport = transport
        self.disk = disk
        self.askWait = askWait
        self.appHere = appHere
        self.worldNow = worldNow
        let world = worldNow()
        session = try Self.opened(kept: kept, plan: plan, views: views, disk: disk, world: world, logger: logger)
        toldWorld = [.online(world.online), .clear(world.clear)]
    }

    /// A session over `plan` and `views`, given back what the disk keeps
    /// for `kept`, and told the clock and `world`.
    private static func opened(kept: NuxDisk.Kept, plan: Data, views: Data, disk: NuxDisk,
                               world: (online: Bool, clear: Bool), logger: Logger) throws -> NuxieMachineSession {
        let session = try NuxieMachineSession(plan: plan, views: views)
        if let bytes = disk.read(kept) {
            do {
                try session.restore(bytes)
            } catch {
                logger.error("""
                    nux.disk \(kept.experience, privacy: .public) not taken back: \
                    \(String(describing: error), privacy: .public)
                    """)
            }
        }
        let now = nuxieMachineNow()
        _ = try session.clock(NuxClock(), now: now)
        _ = try session.online(world.online, now: now)
        _ = try session.clear(world.clear, now: now)
        return session
    }

    /// A fault ended the session (a write it cannot carry, or the host's own,
    /// such as a first frame past its deadline): it answers every delivery
    /// with `ended`, and the C library asks for a new session to start
    /// again. The device makes one from what its disk keeps, as at a
    /// launch, so the Experience can start again. Only while no edge holds
    /// the session.
    private func renewIfEnded() {
        guard !ended, edge == nil else { return }
        do {
            // Telling the clock again, with no record open, tells whether
            // the session ended.
            let now = nuxieMachineNow()
            try direct { session in ((), try session.clock(NuxClock(), now: now)) }
            return
        } catch NuxieMachineError.ended {
            // Made again below.
        } catch {
            fail(error, doing: "whether the session ended")
            return
        }
        do {
            let world = worldNow()
            session = try Self.opened(kept: kept, plan: plan, views: views, disk: disk, world: world, logger: logger)
            toldWorld = [.online(world.online), .clear(world.clear)]
            // Where she is now, before anything else reaches the new
            // session: it knows nothing of her until told.
            let here = appHere()
            let now = nuxieMachineNow()
            try direct { session in ((), try session.presence(here: here, now: now)) }
            toldHere = here
            logger.info("nux.device \(self.kept.experience, privacy: .public): a fault ended the session; made again")
        } catch {
            fail(error, doing: "making the session again")
        }
    }

    // MARK: The host

    /// Walk the launch. Its ask settles once answered or failed, or once
    /// `askWait` has passed with neither: the walk goes on waiting for the
    /// answer, but a record no longer does. A record that starts while the
    /// walk still waits runs on what the phone knows: that she is here
    /// ([`hereBeforeStart()`]).
    func launch() {
        let wait = askWait
        let waited = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.askSettled()
        }
        walk { device in
            await device.ask()
            waited.cancel()
            device.askSettled()
            await device.tell(here: device.appHere())
            await device.serverPart()
        }
    }

    private func askSettled() {
        guard !asked, !ended else { return }
        asked = true
        onAsked?()
    }

    /// Before a record starts on the session: when she is in the app but the
    /// session was last told she is away (she left, came back, and the
    /// foreground walk still waits on its ask), tell it she is here, so the
    /// record runs on what the phone knows. The walk's own `here` after its
    /// ask tells the same again, which changes nothing.
    func hereBeforeStart() async {
        guard !ended, appHere(), toldHere == false else { return }
        await tell(here: true)
    }

    /// The person came back to the app (`here`) or left it. Coming back
    /// walks as a launch does from the ask on. Leaving tells the session she
    /// is away at once, not after the walks before it, then posts what that
    /// leaves it to say, under a background task, so it reaches the server
    /// before the app is suspended.
    func presence(here: Bool) {
        guard !ended else { return }
        if here {
            walk { device in
                await device.ask()
                // She may have left again while the ask was out: that
                // departure was told at once, so this tells where she is
                // now, never the coming back it began from.
                await device.tell(here: device.appHere())
                await device.serverPart()
            }
        } else {
            let held = NuxieMachineBackgroundTask(named: "nuxie.nux.close")
            let told = Task { [weak self] in await self?.tell(here: false) }
            // The walks before it are cut short: a request they wait on ends
            // at once as one not answered (everything kept, asked or posted
            // again at the next step), so the close's post runs within the
            // background task's time.
            walking.values.forEach { $0.cancel() }
            walk(then: { held.end() }) { device in
                await told.value
                await device.post(reaching: true)
            }
        }
    }

    /// The device has a connection again.
    func reconnected() {
        walk { device in
            if device.owesAsk { await device.ask() }
            await device.serverPart()
        }
    }

    /// What the host says of the world changed. While a record's presenter
    /// hears the world, the host tells it there; otherwise the device tells
    /// its session, while no edge holds it. The same clear or connection
    /// again is not told.
    func world(_ word: NuxieMachineWorldWord) {
        guard !ended, edge == nil else { return }
        switch word {
        case .clear, .online:
            guard !toldWorld.contains(word) else { return }
            toldWorld.removeAll { Self.sameKind($0, word) }
            toldWorld.append(word)
        case .clock:
            break
        }
        let now = nuxieMachineNow()
        do {
            try direct { session -> ((), [NuxieMachineRow]) in
                switch word {
                case .clear(let clear): return ((), try session.clear(clear, now: now))
                case .online(let online): return ((), try session.online(online, now: now))
                case .clock(let clock): return ((), try session.clock(clock, now: now))
                }
            }
        } catch {
            logger.error("nux.world \(self.kept.experience, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private static func sameKind(_ one: NuxieMachineWorldWord, _ other: NuxieMachineWorldWord) -> Bool {
        switch (one, other) {
        case (.clear, .clear), (.online, .online), (.clock, .clock): true
        default: false
        }
    }

    /// Wait until no edge holds the session, so a record may open one.
    func free() async {
        while let returning { await returning.task.value }
    }

    /// Lend the session to `edge`, the edge of the record `presenter` runs,
    /// until the record is over ([`recordOver(of:)`]).
    func lend(_ edge: NuxieMachineEdge, to presenter: NuxieMachineSheetPresenter) {
        self.edge = edge
        self.presenter = presenter
        toldWorld = []
    }

    /// Whether the record's presenter hears where the person is: it tells
    /// the session in its own lane while it does.
    private var presenterHears: NuxieMachineSheetPresenter? {
        guard let presenter, presenter.hearsPresence else { return nil }
        return presenter
    }

    /// The record `presenter` runs is over: when its edge holds the session,
    /// the edge closes, and once it has, the device calls the session itself
    /// again. A record whose edge was already given back, or never lent,
    /// gives back nothing, so a later record's edge stays lent.
    func recordOver(of presenter: NuxieMachineSheetPresenter?) {
        guard let edge, let presenter, presenter === self.presenter, returning?.edge !== edge else { return }
        self.presenter = nil
        returning = (edge, Task { [weak self] in
            try? await edge.close()
            guard let self else { return }
            // A call of the device's queued on the edge still runs after its
            // close, on the edge: wait for each, so the session is never
            // called from two places. Checked again here, with no wait
            // between the check and the edge going.
            while self.edgeCalls > 0 {
                await withCheckedContinuation { self.edgeCallsDrained.append($0) }
            }
            guard self.returning?.edge === edge else { return }
            self.returning = nil
            self.edge = nil
            self.renewIfEnded()
        })
    }

    /// The device goes: nothing more is called, said or written, as after a
    /// kill. A record's edge is closed by its presenter.
    func end() {
        ended = true
        fence.close()
        walks?.cancel()
        onCopy = nil
        onLetGo = nil
        onAsked = nil
    }

    /// What an edge over this device's session is handed after every
    /// delivery: the disk is written, and a write that changed it is a step.
    nonisolated func keepDisk() -> @Sendable (Data) -> Void {
        let fence = fence
        let disk = disk
        let kept = kept
        return { [weak self] bytes in
            guard fence.write(bytes, to: disk, as: kept) else { return }
            Task { @MainActor in self?.stepped() }
        }
    }

    // MARK: Walks

    /// Run `body` after every walk asked for before it, and `then` once it
    /// is over or will not run.
    private func walk(then: @escaping @MainActor () -> Void = {},
                      _ body: @escaping @MainActor (NuxDevice) async -> Void) {
        let before = walks
        walksAsked += 1
        let key = walksAsked
        // On the main actor, as the device is: it runs no earlier than the
        // line after this one, so it is among the walks before it finishes.
        let next = Task { [weak self] in
            await before?.value
            defer {
                then()
                self?.walking[key] = nil
            }
            guard let self, !self.ended, !Task.isCancelled else { return }
            await body(self)
        }
        walks = next
        walking[key] = next
    }

    /// A step left the disk changed: once the launch's ask has settled, say
    /// what it left unsaid and post it, unless a post already waits.
    private func stepped() {
        guard asked, !ended, !refused, !postWaiting else { return }
        postWaiting = true
        walk { device in
            device.postWaiting = false
            await device.post(reaching: false)
        }
    }

    /// The server's part of a walk: reach it and post what is said, take a
    /// copy when the device holds none, and ask about each call out.
    private func serverPart() async {
        guard await post(reaching: true) else { return }
        await takeCopy()
        await askAboutCalls()
    }

    /// Ask whether the copy the device holds, or none, is current, and hand
    /// in the answer. While a start it made is still unsaid it asks nothing.
    /// With no connection the post fails at once and nothing is heard.
    private func ask() async {
        guard !refused else { return }
        // Owed until an answer is handed in: an ask that fails, or is not
        // answered, is asked again at the next reconnect.
        owesAsk = true
        do {
            guard let bytes = try await call({ session in (try session.askIfCurrent(), []) }) else {
                return
            }
            guard case .answer(let answer) = await send(.askIfCurrent, bytes) else { return }
            try await call { session in ((), try session.answer(answer)) }
            owesAsk = false
            await letGoIfDone()
        } catch {
            fail(error, doing: "the ask")
        }
    }

    /// Say she is here or away, in the record's presenter's lane while it
    /// hears it.
    private func tell(here: Bool) async {
        toldHere = here
        if let presenter = presenterHears {
            await presenter.presence(here: here)
            return
        }
        let now = nuxieMachineNow()
        do {
            try await call { session in ((), try session.presence(here: here, now: now)) }
        } catch {
            fail(error, doing: "presence")
        }
    }

    /// Say everything the device has still to say, after `reached` when it
    /// is `reaching` the server on a walk, and post each report, oldest
    /// first, one per request, handing each answer to `taken`. True once
    /// every report was taken.
    @discardableResult
    private func post(reaching: Bool) async -> Bool {
        guard !refused else { return false }
        do {
            let reports = try await call { session in
                if reaching { try session.reached() }
                try session.say()
                return (try session.reports(), [])
            }
            for report in reports {
                switch await send(.report, report.bytes) {
                case .answer(let taken):
                    try await call { session in ((), try session.taken(taken)) }
                case .notCurrent:
                    owesAsk = true
                    return false
                case .later, .faulted, .refused:
                    return false
                }
            }
            await letGoIfDone()
            return true
        } catch {
            fail(error, doing: "a post")
            return false
        }
    }

    /// With no copy and no record running, take the copy the server holds
    /// for this device, or none, and hand it to the host to begin a record
    /// from.
    private func takeCopy() async {
        guard edge == nil, returning == nil, !refused else { return }
        do {
            guard !(try direct { session in (try session.recordOpen(), []) }) else { return }
        } catch {
            fail(error, doing: "whether a copy is held")
            return
        }
        guard case .answer(let copy) = await send(.takeCopy, Data()) else { return }
        onCopy?(copy)
    }

    /// Ask about each send into a mutation the copy made at the server, and
    /// hand in each answer.
    private func askAboutCalls() async {
        do {
            let asks = try await call { session in (try session.callAsks(), []) }
            for ask in asks {
                guard case .answer(let answer) = await send(.askAboutCall, ask.bytes) else { return }
                let now = nuxieMachineNow()
                let answered = try await call { session in
                    let asked = try session.asked(ask.call, answer: answer, now: now)
                    return (asked.answered, asked.rows)
                }
                switch answered {
                case .offline:
                    logger.info("nux.asked \(self.kept.experience, privacy: .public): a send never arrived")
                case nil:
                    // Too much unsaid: the answer was handed in, what it
                    // made of it is not known; asked again at the next walk.
                    logger.info("nux.asked \(self.kept.experience, privacy: .public): outcome unknown, too much unsaid")
                case .replied, .waits:
                    break
                }
            }
        } catch {
            fail(error, doing: "the calls out")
        }
    }

    /// The copy a record ran on was let go once the server heard its ending
    /// or answered it is not current: the host ends that record.
    private func letGoIfDone() async {
        guard presenter != nil else { return }
        do {
            if !(try await call({ session in (try session.recordOpen(), []) })) { onLetGo?() }
        } catch {
            fail(error, doing: "whether the record is open")
        }
    }

    /// Post one request and say what came of it. A refusal stops every
    /// request for her this launch.
    private func send(_ kind: NuxRequest.Kind, _ body: Data) async -> NuxReply {
        let reply = await transport.post(NuxRequest(kind: kind, experienceId: kept.experience,
                                                    planSha256: kept.plan, open: appHere(), body: body),
                                         for: kept.person)
        switch reply {
        case .refused(let code):
            refused = true
            logger.error("nux.server \(self.kept.experience, privacy: .public) refused this device: \(code, privacy: .public)")
        case .faulted(let code):
            logger.error("nux.server \(self.kept.experience, privacy: .public) could not read a \(kind.rawValue, privacy: .public): \(code, privacy: .public)")
        case .answer, .later, .notCurrent:
            break
        }
        return reply
    }

    private func fail(_ error: any Error, doing what: String) {
        logger.error("nux.device \(self.kept.experience, privacy: .public) \(what, privacy: .public): \(String(describing: error), privacy: .public)")
    }

    // MARK: The session

    /// Call the session: in the turns of the edge that holds it, its rows
    /// applied there, and as a delivery in the lane of the record's
    /// presenter while it runs one, so the reports the call leaves are taken
    /// and the plan read after it, as after every delivery; otherwise here,
    /// with the disk written after.
    private func call<Value: Sendable>(
        _ body: @escaping @Sendable (NuxieMachineSession) throws -> (Value, [NuxieMachineRow])
    ) async throws -> Value {
        guard !ended else { throw CancellationError() }
        guard let edge else { return try direct(body) }
        edgeCalls += 1
        defer {
            edgeCalls -= 1
            if edgeCalls == 0 {
                let waiting = edgeCallsDrained
                edgeCallsDrained = []
                waiting.forEach { $0.resume() }
            }
        }
        if let presenter, let answered = await presenter.server(body) { return try answered.get() }
        return try await edge.server(now: nuxieMachineNow(), body)
    }

    /// Call the session here, while no edge holds it, and write the disk.
    /// Rows it leaves have no record to go to, and are logged.
    private func direct<Value>(_ body: (NuxieMachineSession) throws -> (Value, [NuxieMachineRow])) throws -> Value {
        let (value, rows) = try body(session)
        if !rows.isEmpty {
            logger.info("nux.device \(self.kept.experience, privacy: .public): \(rows.count) rows with no record open")
        }
        keep(try session.disk())
        return value
    }

    private func keep(_ bytes: Data) {
        guard fence.write(bytes, to: disk, as: kept) else { return }
        stepped()
    }
}

/// Whether a device may still write its disk, and the bytes it last tried to
/// write. The host closes it as the device goes, before it keeps or prunes
/// the disks: a write in flight finishes first, and none comes after.
final class NuxDiskFence: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var last: Data?

    /// Write `bytes` as `kept` names, unless the fence is closed or they are
    /// the bytes last tried. True when they were new, whether or not the
    /// write held: the session's state changed either way, and a write that
    /// failed is not tried again for the same bytes, so the step is counted
    /// once.
    func write(_ bytes: Data, to disk: NuxDisk, as kept: NuxDisk.Kept) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard open, bytes != last else { return false }
        last = bytes
        do {
            try disk.write(bytes, as: kept)
        } catch {
            Logger(subsystem: "io.nuxie.sdk", category: "NuxDevice").error("""
                nux.disk \(kept.experience, privacy: .public) not written: \(String(describing: error), privacy: .public)
                """)
        }
        return true
    }

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }
}
#endif
