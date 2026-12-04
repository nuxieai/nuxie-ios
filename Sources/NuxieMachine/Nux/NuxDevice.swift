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
/// Three owners, one for each thing that went wrong when two places held
/// it:
///
/// - **The lane** owns the session. Every call on it is an entry in the
///   device's one lane, run one at a time in the order asked
///   ([`call(again:_:)`]). An entry holds the session for one call and never
///   across a wait on the server: a call's body is synchronous, so it
///   cannot await a request, and a request asserts it is not made from
///   inside an entry ([`send(_:_:)`]). While a record runs on the session
///   its edge holds it ([`lend(to:making:)`]), and an entry runs as a
///   delivery in the lane of the record's presenter, so the rows a call
///   leaves are applied and shown ([`NuxieMachineEdge.server(now:_:)`]);
///   otherwise the entry calls the session here, on the main actor. Giving
///   the session back is an entry too ([`recordOver(of:)`]): every entry
///   asked for before it runs on the edge, every one after it here.
/// - **What is true now**, where the person is, the connection and whether
///   the screen is clear, is the host's: the device reads it fresh each time
///   it tells the session ([`reconcile(_:)`]), as each walk reaches its
///   presence, as she leaves, as the session is lent or given back, and as
///   it is made again. The session takes the same value again as nothing
///   (`nux_machine.h`).
/// - **Requests** are one slot for each kind: the ask (a newer ask
///   supersedes one still out, and that one's late answer is dropped),
///   reports (one post at a time, oldest first; a post asked for while one
///   waits joins it), the copy and the calls out (one at a time; a second
///   waits for the first and checks again). Each kind is safe to repeat at
///   the server, so nothing is cancelled when she leaves; the device's end
///   cancels everything. While a report's post is wanted or out the device
///   holds a background task ([`holdFinish()`]), so her leaving reaches the
///   server before the app is suspended.
///
/// After every call that delivers something, and after `reached` and `say`,
/// the session's disk is written again (`nux_machine.h`, THE DEVICE AND THE
/// SERVER, step 1): by the edge after each of its deliveries, and here after
/// each call the device makes ([`keep(_:)`]). Each write that changed the
/// bytes is a step that may have left something unsaid, so the device says
/// it and posts what it said ([`stepped()`]).
///
/// The disk is written only once what it is kept for is said beside it
/// ([`NuxDiskFence`]), and each write that holds hands the tracks the
/// session lists to the host's queue ([`NuxTracks`]), whose capture runs in
/// a task of its own, after the step and the write. The server's answer to
/// a report takes the tracks it carried out of the disk, so it is handed in
/// only once each track the session lists is captured; otherwise the walk
/// stops and the next one posts the report again. Her leaving cancels no
/// capture; the device's end cancels the answer that waits for one, and the
/// host's end lets every capture already handed finish.
///
/// It talks with the server in walks, each in the order of the client
/// host's `order.rs` with the header's calls:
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
///   server and posts what it says.
///
/// Walks do not wait on each other: each step waits for its own kind's
/// slot, so a later walk's report may go out while an earlier walk's ask is
/// still out. The server takes each kind as its own input, keyed so a
/// repeat changes nothing. Each request is one item. A request the server
/// does not answer leaves everything kept, and the walk stops: the same is
/// posted again at the next step, foreground or reconnect. Nothing is
/// retried on a timer.
@MainActor
final class NuxDevice {
    /// Whose it is, which Experience and which plan: the file its disk is
    /// kept in, too.
    let kept: NuxDisk.Kept
    /// The SHA-256 of the views its session opened over: a publication whose
    /// views changed with the same plan needs a device of its own.
    let viewsSHA256: String
    /// The session, the lane's: made again from what the disk keeps when a
    /// fault ended the one before ([`renew()`]).
    private var session: NuxieMachineSession
    private let plan: Data
    private let views: Data
    private let transport: any NuxTransport
    private let disk: NuxDisk
    private let fence: NuxDiskFence
    /// Where the tracks its session lists go ([`NuxTracks`]): none for a
    /// host that queues none.
    private let tracks: NuxTracks?
    /// Whether the person is in the app, as the host has it now.
    private let appHere: @MainActor () -> Bool
    /// The connection and whether the screen is clear, as the host has them
    /// now.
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

    // The lane.

    /// The last entry asked for: each waits for the one before it.
    private var laneTail: Task<Void, Never>?
    /// The edge that holds the session while a record runs on it, and the
    /// record's presenter, until the edge is back. The lane gives the edge
    /// back; the presenter goes as the record is over.
    private var edge: NuxieMachineEdge?
    private weak var presenter: NuxieMachineSheetPresenter?
    /// The entry that gives the session back, until it has run.
    private var handingBack: Task<Void, Never>?
    /// Whether the session has been told where she is: not before the
    /// launch's ask, as `order.rs` has it, unless she leaves first.
    private var hereTold = false
    /// The notices that she left or came back, as received and not yet
    /// told, oldest first, each with the moment it was received at, as a
    /// record's presenter keeps them ([`NuxieMachinePresenceNotices`]). An
    /// author's `away` and `since` count from these moments, so a notice is
    /// told at its own, however late its telling comes: while the session
    /// is lent to a record whose presenter hears where she is, each is
    /// handed to the presenter as it is received; otherwise each is told at
    /// the next reconcile that tells where she is, in order.
    private var notices = NuxieMachinePresenceNotices()
    /// The value of the last notice received: a notice the same as it is
    /// not kept, so two in a row collapse to the first.
    private var lastHere: Bool?
    /// A reconcile of the world asked for and not yet run: later asks join
    /// it.
    private var worldQueued = false

    // Requests.

    /// The cancels of every request and walk under way, by the order made.
    private var underWay: [Int: () -> Void] = [:]
    private var made = 0
    /// The ask's ticket: each ask takes the next, and only the newest one's
    /// answer is handed in.
    private var askTicket = 0
    /// Cancels the request of the ask still out.
    private var askOut: (() -> Void)?
    /// The newest ask is under way: asked of the session or out.
    private var asking = false
    /// The timer that settles the launch's ask after `askWait`.
    private var waited: Task<Void, Never>?
    /// The last post asked for, and the one that has not begun yet, which a
    /// post asked for now joins.
    private var postTail: Task<Bool?, Never>?
    private var postQueued: Task<Bool?, Never>?
    /// The post that begins next says `reached` first.
    private var reachOwed = false
    /// Some post has reached the server this launch: until then a step
    /// leaves what it said for the walk's own post.
    private var reachedOnce = false
    /// The posts asked for and not yet over, and the background task held
    /// while any is.
    private var postsOut = 0
    private var finish: NuxieMachineBackgroundTask?
    private var copyTail: Task<Void?, Never>?
    private var callsTail: Task<Void?, Never>?

    /// Whether the launch's ask has settled: answered, not asked (a start
    /// it made is still unsaid, or the server refused this device), failed
    /// (no connection fails at once), or not answered within `askWait`.
    /// A newer ask that supersedes it settles it as it would have. Once
    /// settled it stays so.
    private(set) var asked = false
    /// Whether the device asks again at the next reconnect: no answer heard
    /// since one was owed.
    private var owesAsk = true
    /// The server will not hear this device for this person, with the code
    /// it said: nothing more is sent this launch.
    private var refusal: String?
    private var refused: Bool { refusal != nil }
    /// The device was let go: nothing more is called or written.
    private(set) var ended = false

    /// The device of `kept` over the plan and views of its publication
    /// (`views` with the SHA-256 `viewsSHA256`): opened, given back what it
    /// kept on disk, and told the person's clock, the connection and
    /// whether the screen is clear as they are now. Its disk is written
    /// only once what it is kept for is said beside it, and the tracks its
    /// session lists go to `tracks` after each write.
    init(kept: NuxDisk.Kept, plan: Data, views: Data, viewsSHA256: String, transport: any NuxTransport,
         disk: NuxDisk, tracks: NuxTracks?, askWait: TimeInterval, appHere: @escaping @MainActor () -> Bool,
         worldNow: @escaping @MainActor () -> (online: Bool, clear: Bool)) throws {
        self.kept = kept
        self.viewsSHA256 = viewsSHA256
        self.plan = plan
        self.views = views
        self.transport = transport
        self.disk = disk
        fence = NuxDiskFence(views: viewsSHA256)
        self.tracks = tracks
        self.askWait = askWait
        self.appHere = appHere
        self.worldNow = worldNow
        session = try Self.opened(kept: kept, plan: plan, views: views, disk: disk, world: worldNow(),
                                  logger: logger)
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

    // MARK: The host

    /// Walk the launch. Its ask settles once answered or failed, or once
    /// `askWait` has passed with neither: the walk goes on waiting for the
    /// answer, but a record no longer does, and runs on what the phone
    /// knows.
    func launch() {
        // Where she is as the launch opens: its first presence says since
        // when.
        receive(here: appHere())
        let wait = askWait
        waited = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.askSettled()
        }
        walk { device in
            guard await device.ask() else { return }
            await device.reconcile(.asked)
            await device.serverPart()
        }
    }

    /// The person came back to the app (`here`) or left it. The notice is
    /// kept at once, with the moment it was received at, and told in order
    /// at that moment ([`notices`]); one the same as the last received is
    /// not kept. Coming back walks as a launch does from the ask on, and
    /// holds the background task again for a post still wanted. Leaving
    /// tells the session she is away at once, then posts what that leaves
    /// it to say; nothing under way is cut short.
    func presence(here: Bool) {
        guard !ended else { return }
        receive(here: here)
        if edge != nil, let presenter, presenter.hearsPresence,
           let last = hand(takeNotices(asked: false), to: presenter) {
            Task { await presenter.tellPresences(receivedAt: last) }
        }
        if here {
            holdFinish()
            walk { device in
                guard await device.ask() else { return }
                await device.reconcile(.asked)
                await device.serverPart()
            }
        } else {
            // Held from her leaving until its post is over.
            postsOut += 1
            holdFinish()
            walk(then: { device in
                device.postsOut -= 1
                device.holdFinish()
            }) { device in
                await device.reconcile(.received)
                await device.post(reaching: true)
            }
        }
    }

    /// The device has a connection again. An ask still out is not asked
    /// again: the walk that made it goes on with the server's part.
    func reconnected() {
        guard !ended else { return }
        walk { device in
            if device.owesAsk {
                guard !device.asking, await device.ask() else { return }
            }
            await device.serverPart()
        }
    }

    /// What the host says of the world changed. While a record's presenter
    /// hears it, the host tells it there, and the session is told again as
    /// it comes back; otherwise the device tells its session what is true
    /// now. Her clock is handed in again as it is said.
    func world(_ word: NuxieMachineWorldWord) {
        guard !ended else { return }
        switch word {
        case .clock(let clock):
            spawnEntry { device in
                guard device.edge == nil else { return }
                let now = nuxieMachineNow()
                do {
                    try device.direct { session in ((), try session.clock(clock, now: now)) }
                } catch {
                    device.fail(error, doing: "the clock")
                }
            }
        case .clear, .online:
            guard !worldQueued else { return }
            worldQueued = true
            spawnEntry { device in
                device.worldQueued = false
                guard device.edge == nil else { return }
                await device.reconciled(.world)
            }
        }
    }

    /// Wait until no edge holds the session, then tell it what is true now,
    /// so a record that `presenter` runs may open on it and run on what the
    /// phone knows. From then on, until the session is lent, where she is
    /// is told to the session here and to `presenter` too, which keeps it
    /// and tells it again before its start: it starts knowing what the
    /// session was told, however late she leaves or comes back.
    func free(for presenter: NuxieMachineSheetPresenter) async {
        while let handingBack {
            await handingBack.value
            if self.handingBack == handingBack { self.handingBack = nil }
        }
        guard !ended else { return }
        self.presenter = presenter
        if session.told.here == false { await presenter.presence(here: false) }
        await reconcile(.received)
    }

    /// Lend the session to the edge `making` makes of it, the edge of the
    /// record `presenter` runs, until the record is over
    /// ([`recordOver(of:)`]). Called once [`free(for:)`] has returned,
    /// between entries: every entry from now runs on that edge.
    func lend(to presenter: NuxieMachineSheetPresenter,
              making: (NuxieMachineSession) -> NuxieMachineEdge) -> NuxieMachineEdge {
        let edge = making(session)
        self.edge = edge
        self.presenter = presenter
        return edge
    }

    /// The record `presenter` runs is over: when its edge holds the session,
    /// the edge closes and gives it back, in the lane, after every entry
    /// asked for before; then the session is made again if a fault ended
    /// it, and told what is true now. A record whose edge was already given
    /// back, or never lent, gives back nothing, so a later record's edge
    /// stays lent.
    func recordOver(of presenter: NuxieMachineSheetPresenter?) {
        guard let edge, let presenter, presenter === self.presenter else { return }
        // From now nothing goes through the presenter: what is asked for
        // before the entry below still runs on the edge.
        self.presenter = nil
        handingBack = NuxDeviceLane.$entered.withValue(false) {
            Task { [weak self] in
                try? await self?.lane { device in
                    try? await edge.close()
                    guard device.edge === edge else { return }
                    device.edge = nil
                    guard !device.ended else { return }
                    device.renewIfEnded()
                    await device.reconciled(.handedBack)
                }
            }
        }
    }

    /// The device goes: nothing more is called, said or written, as after a
    /// kill. Every request and walk under way is cancelled, and the
    /// background task let go. A record's edge is closed by its presenter.
    func end() {
        ended = true
        fence.close()
        let cancels = underWay.values
        underWay = [:]
        cancels.forEach { $0() }
        waited?.cancel()
        askOut = nil
        postQueued = nil
        finish?.end()
        finish = nil
        onCopy = nil
        onLetGo = nil
        onAsked = nil
    }

    /// What an edge over this device's session is handed after every
    /// delivery: the disk is written, and a write that changed it is a step.
    /// True when the disk holds the bytes, so the edge hands the tracks
    /// they list to [`tracked()`].
    nonisolated func keepDisk() -> @Sendable (Data) -> Bool {
        let fence = fence
        let disk = disk
        let kept = kept
        return { [weak self] bytes in
            let wrote = fence.write(bytes, to: disk, as: kept)
            if wrote.changed { Task { @MainActor in self?.stepped() } }
            return wrote.held
        }
    }

    /// Where an edge over this device's session hands the tracks the
    /// session lists, once the disk that holds them is written: to the
    /// host's queue, for the person and Experience the device is kept for.
    /// The capture runs in a task of its own, after the delivery.
    nonisolated func tracked() -> @Sendable ([NuxieMachineTrack]) -> Void {
        let tracks = tracks
        let kept = kept
        return { listed in tracks?.hand(listed, experience: kept.experience, person: kept.person) }
    }

    /// What its session was last told of where she is and the world.
    var told: NuxieMachineTold { session.told }

    /// End the session as a host's own fault ends it, on the record that
    /// runs on it: for tests.
    func fault() async {
        do {
            try await call(again: false) { session in ((), try session.hostFault(.firstFrameDeadline)) }
        } catch {
            fail(error, doing: "a fault")
        }
    }

    // MARK: Walks

    /// Walk `body`, and `then` once it is over or will not run. Under way
    /// until then: the device's end cancels it.
    private func walk(then: @escaping @Sendable @MainActor (NuxDevice) -> Void = { _ in },
                      _ body: @escaping @Sendable @MainActor (NuxDevice) async -> Void) {
        spawn { device in
            await body(device)
            then(device)
        } ifNot: { device in
            then(device)
        }
    }

    /// A step left the disk changed: once the launch's ask has settled and
    /// a post has reached the server, say what it left unsaid and post it.
    /// Before then the walk's own post says it.
    private func stepped() {
        guard asked, reachedOnce, !ended, !refused else { return }
        walk { device in await device.post(reaching: false) }
    }

    /// The server's part of a walk: reach it and post what is said, take a
    /// copy when the device holds none, and ask about each call out.
    private func serverPart() async {
        guard await post(reaching: true) else { return }
        await takeCopy()
        await askAboutCalls()
    }

    // MARK: Requests

    /// Ask whether the copy the device holds, or none, is current, and hand
    /// in the answer. While a start it made is still unsaid it asks nothing.
    /// With no connection the post fails at once and nothing is heard. A
    /// newer ask, coming back's, supersedes this one: its request is
    /// cancelled, its late answer dropped, and false is returned, so its
    /// walk stops; the newer walk goes on in its place. An answer is handed
    /// in only while the device holds the copy it asked about, or still
    /// none: a copy begun here since was never asked about, and the answer
    /// is dropped. Any other outcome settles the launch's ask.
    private func ask() async -> Bool {
        askTicket += 1
        let ticket = askTicket
        askOut?()
        askOut = nil
        asking = true
        defer { if askTicket == ticket { asking = false } }
        guard !refused else {
            askSettled()
            return true
        }
        // Owed until an answer is handed in: an ask that fails, or is not
        // answered, is asked again at the next reconnect.
        owesAsk = true
        do {
            guard let bytes = try await call(again: true, { session in (try session.askIfCurrent(), []) }) else {
                guard askTicket == ticket else { return false }
                askSettled()
                return true
            }
            guard askTicket == ticket else { return false }
            let request = spawn { device in await device.send(.askIfCurrent, bytes) }
            askOut = { request.cancel() }
            let reply = await request.value
            guard askTicket == ticket else {
                logger.info("nux.ask \(self.kept.experience, privacy: .public): a superseded ask's answer is dropped")
                return false
            }
            askOut = nil
            guard case .answer(let answer)? = reply else {
                askSettled()
                return true
            }
            guard !ended else { throw CancellationError() }
            let handedIn = try await lane { device -> Bool in
                // Superseded while it waited for the lane: the newer ask
                // hands in its own answer.
                guard device.askTicket == ticket else { return false }
                return try await device.run(again: false) { session in
                    // The answer is to the copy asked about. A copy begun
                    // here since (the launch's wait passed) was never asked
                    // about: its start is the server's to decide once said.
                    guard try session.askIfCurrent() == bytes else { return (false, []) }
                    return (true, try session.answer(answer))
                }
            }
            // A newer ask that began while the answer waited for the lane
            // owes its own answer: this one clears nothing and its walk
            // stops.
            guard askTicket == ticket else { return false }
            guard handedIn else {
                logger.info("nux.ask \(self.kept.experience, privacy: .public): the copy changed while asked about; the answer is dropped")
                askSettled()
                return true
            }
            owesAsk = false
            askSettled()
            await letGoIfDone()
            return true
        } catch {
            fail(error, doing: "the ask")
            guard askTicket == ticket else { return false }
            askSettled()
            return true
        }
    }

    private func askSettled() {
        guard !asked, !ended else { return }
        asked = true
        waited?.cancel()
        onAsked?()
    }

    /// Say everything the device has still to say, after `reached` when it
    /// is `reaching` the server on a walk, and post each report, oldest
    /// first, one per request, handing each answer to `taken`. One post at
    /// a time; a post asked for while one waits to begin joins it. True
    /// once every report was taken.
    @discardableResult
    private func post(reaching: Bool) async -> Bool {
        postsOut += 1
        holdFinish()
        defer {
            postsOut -= 1
            holdFinish()
        }
        if reaching { reachOwed = true }
        if let postQueued { return await postQueued.value ?? false }
        let before = postTail
        let next = spawn { device -> Bool in
            _ = await before?.value
            // Begun: a post asked for from now waits for this one.
            device.postQueued = nil
            return await device.postNow()
        }
        postQueued = next
        postTail = next
        return await next.value ?? false
    }

    private func postNow() async -> Bool {
        guard !refused, !ended else { return false }
        let reaching = reachOwed
        reachOwed = false
        do {
            let reports = try await call(again: true) { session in
                if reaching { try session.reached() }
                try session.say()
                return (try session.reports(), [])
            }
            if reaching { reachedOnce = true }
            for report in reports {
                switch await send(.report, report.bytes) {
                case .answer(let taken):
                    // The answer takes the tracks the report carried out of
                    // what the device keeps: each is captured first, or the
                    // answer waits for the next walk, which posts the report
                    // again and is answered again.
                    guard try await tracksCaptured() else {
                        logger.info("nux.post \(self.kept.experience, privacy: .public): a track is not captured; the answer waits")
                        return false
                    }
                    try await call(again: false) { session in ((), try session.taken(taken)) }
                case .notCurrent, .later, .faulted, .refused:
                    // A not-current answer owes the ask ([`send(_:_:)`]).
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

    /// Hold the background task while a post is wanted or out, begun again
    /// when the system took it back and one still is; let it go once none
    /// is.
    private func holdFinish() {
        if postsOut > 0, !ended {
            if finish?.held != true { finish = NuxieMachineBackgroundTask(named: "nuxie.nux.post") }
        } else {
            finish?.end()
            finish = nil
        }
    }

    /// With no copy and no record running, take the copy the server holds
    /// for this device, or none, and hand it to the host to begin a record
    /// from. One at a time: a second waits for the first and checks again.
    private func takeCopy() async {
        let before = copyTail
        let next = spawn { device in
            await before?.value
            await device.takeCopyNow()
        }
        copyTail = next
        _ = await next.value
    }

    private func takeCopyNow() async {
        guard edge == nil, !refused else { return }
        do {
            guard !(try await call(again: true) { session in (try session.recordOpen(), []) }) else { return }
        } catch {
            fail(error, doing: "whether a copy is held")
            return
        }
        guard case .answer(let copy) = await send(.takeCopy, Data()) else { return }
        onCopy?(copy)
    }

    /// Ask about each send into a mutation the copy made at the server, and
    /// hand in each answer. One at a time, as the copy is.
    private func askAboutCalls() async {
        let before = callsTail
        let next = spawn { device in
            await before?.value
            await device.askAboutCallsNow()
        }
        callsTail = next
        _ = await next.value
    }

    private func askAboutCallsNow() async {
        guard !refused else { return }
        do {
            let asks = try await call(again: true) { session in (try session.callAsks(), []) }
            for ask in asks {
                guard case .answer(let answer) = await send(.askAboutCall, ask.bytes) else { return }
                let now = nuxieMachineNow()
                let answered = try await call(again: false) { session in
                    let asked = try session.asked(ask.call, answer: answer, now: now)
                    return (asked.answered, asked.rows)
                }
                switch answered {
                case .offline:
                    // It never arrived: the session delivered nothing, and
                    // the device replies to it as to a call made with no
                    // connection (`nux_machine_asked`).
                    logger.info("nux.asked \(self.kept.experience, privacy: .public): a send never arrived")
                    let at = nuxieMachineNow()
                    try await call(again: false) { session in
                        ((), try session.reply(ask.call, .failure(NuxieMachineEdge.offline), now: at))
                    }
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
            if !(try await call(again: false, { session in (try session.recordOpen(), []) })) { onLetGo?() }
        } catch {
            fail(error, doing: "whether the record is open")
        }
    }

    /// Post one request and say what came of it. A refusal stops every
    /// request for her this launch, a walk already under way included: once
    /// refused, nothing more is posted, and each request is answered as
    /// refused. A not-current answer to any request owes the ask again.
    /// Never from inside a lane entry: the lane holds the session
    /// for one call, not across a wait on the server.
    private func send(_ kind: NuxRequest.Kind, _ body: Data) async -> NuxReply {
        assert(!NuxDeviceLane.entered, "a request was made from inside a lane entry")
        if let refusal { return .refused(refusal) }
        let reply = await transport.post(NuxRequest(kind: kind, experienceId: kept.experience,
                                                    planSha256: kept.plan, open: appHere(), body: body),
                                         for: kept.person)
        switch reply {
        case .refused(let code):
            refusal = code
            logger.error("nux.server \(self.kept.experience, privacy: .public) refused this device: \(code, privacy: .public)")
        case .faulted(let code):
            logger.error("nux.server \(self.kept.experience, privacy: .public) could not read a \(kind.rawValue, privacy: .public): \(code, privacy: .public)")
        case .notCurrent:
            // Whichever request heard it, the copy is to be asked about
            // again: at the next reconnect at the latest.
            owesAsk = true
        case .answer, .later:
            break
        }
        return reply
    }

    /// Run `body` on the main actor, under way until it is over: the
    /// device's end cancels it, and once ended it does not begin (`ifNot`
    /// runs in its place). It runs outside every lane entry, though an
    /// entry may ask for it.
    @discardableResult
    private func spawn<Value: Sendable>(
        _ body: @escaping @Sendable @MainActor (NuxDevice) async -> Value,
        ifNot: @escaping @Sendable @MainActor (NuxDevice) -> Void = { _ in }
    ) -> Task<Value?, Never> {
        made += 1
        let key = made
        let task = NuxDeviceLane.$entered.withValue(false) {
            Task { @MainActor [weak self] () -> Value? in
                guard let self else { return nil }
                defer { self.underWay[key] = nil }
                guard !self.ended else {
                    ifNot(self)
                    return nil
                }
                return await body(self)
            }
        }
        underWay[key] = { task.cancel() }
        return task
    }

    private func fail(_ error: any Error, doing what: String) {
        logger.error("nux.device \(self.kept.experience, privacy: .public) \(what, privacy: .public): \(String(describing: error), privacy: .public)")
    }

    // MARK: The lane

    /// Run `entry` in the lane, after every entry asked for before it. An
    /// entry never waits on the lane itself: it calls the session through
    /// [`run(again:_:)`], not [`call(again:_:)`].
    private func lane<Value: Sendable>(
        _ entry: @escaping @Sendable @MainActor (NuxDevice) async throws -> Value
    ) async throws -> Value {
        let before = laneTail
        let next = Task { @MainActor [weak self] () async throws -> Value in
            await before?.value
            guard let self else { throw CancellationError() }
            return try await NuxDeviceLane.$entered.withValue(true) { try await entry(self) }
        }
        laneTail = Task { _ = await next.result }
        return try await next.value
    }

    /// Ask for `entry` in the lane, under way: nothing waits for it.
    private func spawnEntry(_ entry: @escaping @Sendable @MainActor (NuxDevice) async -> Void) {
        spawn { device in try? await device.lane(entry) }
    }

    /// Call the session, as an entry in the lane: in the turns of the edge
    /// that holds it, its rows applied there, and as a delivery in the lane
    /// of the record's presenter while it runs one, so the reports the call
    /// leaves are taken and the plan read after it, as after every delivery;
    /// otherwise here, with the disk written after. A session a fault ended
    /// is made again before a call here, and `again` makes the call on the
    /// new one; a server's answer is not made `again`, since the new
    /// session was made from the disk, which still has it to ask or post.
    private func call<Value: Sendable>(
        again: Bool, _ body: @escaping @Sendable (NuxieMachineSession) throws -> (Value, [NuxieMachineRow])
    ) async throws -> Value {
        guard !ended else { throw CancellationError() }
        return try await lane { device in try await device.run(again: again, body) }
    }

    /// Make the call `body` inside an entry.
    private func run<Value: Sendable>(
        again: Bool, _ body: @escaping @Sendable (NuxieMachineSession) throws -> (Value, [NuxieMachineRow])
    ) async throws -> Value {
        guard !ended else { throw CancellationError() }
        if let edge {
            if let presenter, let answered = await presenter.server(body) { return try answered.get() }
            return try await edge.server(now: nuxieMachineNow(), body)
        }
        do {
            return try direct(body)
        } catch NuxieMachineError.ended {
            renew()
            guard again else {
                logger.info("nux.device \(self.kept.experience, privacy: .public): the session had ended; the answer is dropped")
                throw NuxieMachineError.ended
            }
            return try direct(body)
        }
    }

    /// What [`reconcile(_:)`] tells the session of where she is: every
    /// notice waiting, once a walk's ask has settled (`asked`); those that
    /// may be told before it (`received`, [`takeNotices(asked:)`]), as she
    /// leaves and before a record opens; the same as the session comes
    /// back, with her clock too (`handedBack`). `world` tells only the
    /// connection and whether the screen is clear.
    private enum Telling {
        case asked, received, handedBack, world
    }

    /// Keep a notice that she left or came back, received now, unless it is
    /// the same as the last one received.
    private func receive(here: Bool) {
        guard here != lastHere else { return }
        lastHere = here
        _ = notices.receive(here: here, at: nuxieMachineNow())
    }

    /// The notices that may be told now, taken out, oldest first: every
    /// one once the session has been told where she is, or once a walk's
    /// ask has settled (`asked`); before that, as `order.rs` has it, only
    /// from her first leave on, and none while she has not left.
    private func takeNotices(asked: Bool) -> [NuxieMachinePresence] {
        let taken = hereTold || asked ? notices.all() : notices.fromFirstLeave()
        if !taken.isEmpty { hereTold = true }
        return taken
    }

    /// Hand `presences` to `presenter`, each kept there now with its own
    /// moment, in order. Returns the moment the last is kept at, for
    /// waiting until they are told in its lane
    /// ([`NuxieMachineSheetPresenter.tellPresences(receivedAt:)`]); none
    /// when it kept none.
    private func hand(_ presences: [NuxieMachinePresence],
                      to presenter: NuxieMachineSheetPresenter) -> Int64? {
        var last: Int64?
        for presence in presences {
            last = presenter.receivePresence(here: presence.here, at: presence.at) ?? last
        }
        return last
    }

    /// Tell the session what is true now, as an entry in the lane.
    private func reconcile(_ telling: Telling) async {
        guard !ended else { return }
        try? await lane { device in await device.reconciled(telling) }
    }

    /// Tell the session what is true now, inside an entry. While a record's
    /// presenter hears where she is, the notices waiting are handed to it
    /// and told in its lane, and the host tells it the world; otherwise the
    /// session is told the notices `telling` lets it be told, each at its
    /// own moment, oldest first, then the connection and whether the screen
    /// is clear, as they are now. As it comes back, her clock too. A
    /// presenter named for the session and not yet lent it is handed the
    /// same notices ([`free(for:)`]).
    private func reconciled(_ telling: Telling) async {
        guard !ended else { return }
        let presences = telling == .world ? [] : takeNotices(asked: telling == .asked)
        if edge != nil, let presenter, presenter.hearsPresence {
            if let last = hand(presences, to: presenter) { await presenter.tellPresences(receivedAt: last) }
            return
        }
        let world = worldNow()
        let clock = telling == .handedBack
        let now = nuxieMachineNow()
        do {
            _ = try await run(again: true) { session in
                var rows: [NuxieMachineRow] = []
                // Where she is first: each notice was received before now.
                for presence in presences { rows += try session.presence(here: presence.here, now: presence.at) }
                if clock { rows += try session.clock(NuxClock(), now: now) }
                rows += try session.online(world.online, now: now)
                rows += try session.clear(world.clear, now: now)
                return ((), rows)
            }
        } catch {
            fail(error, doing: "telling the session what is true now")
        }
        if edge == nil, let presenter, presenter.hearsPresence,
           let last = hand(presences, to: presenter) {
            await presenter.tellPresences(receivedAt: last)
        }
    }

    /// Whether the session, given back with no edge holding it, was ended
    /// by a fault; if so it is made again. Inside an entry.
    private func renewIfEnded() {
        guard edge == nil, !ended else { return }
        do {
            // Telling the clock again, with no record open, tells whether
            // the session ended.
            let now = nuxieMachineNow()
            try direct { session in ((), try session.clock(NuxClock(), now: now)) }
        } catch NuxieMachineError.ended {
            renew()
        } catch {
            fail(error, doing: "whether the session ended")
        }
    }

    /// A fault ended the session (a write it cannot carry, or the host's
    /// own, such as a first frame past its deadline): it answers every
    /// delivery with `ended`, and the C library asks for a new session to
    /// start again. The device makes one from what its disk keeps, as at a
    /// launch, so the Experience can start again, and tells it where she is
    /// before anything else reaches it: it knows nothing of her until told.
    /// Inside an entry, while no edge holds the session.
    private func renew() {
        do {
            // Where the ended session was last told she is; a notice still
            // waiting is told after, at its own moment.
            let here = session.told.here ?? appHere()
            session = try Self.opened(kept: kept, plan: plan, views: views, disk: disk, world: worldNow(),
                                      logger: logger)
            let now = nuxieMachineNow()
            try direct { session in ((), try session.presence(here: here, now: now)) }
            hereTold = true
            logger.info("nux.device \(self.kept.experience, privacy: .public): a fault ended the session; made again")
        } catch {
            fail(error, doing: "making the session again")
        }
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

    /// Write the disk; once it holds the bytes, hand the tracks they list
    /// to the host's queue, as an edge does after its delivery: the capture
    /// runs in a task of its own. A write that changed the disk is a step.
    private func keep(_ bytes: Data) {
        let wrote = fence.write(bytes, to: disk, as: kept)
        if wrote.held, tracks != nil {
            do {
                tracked()(try session.tracks())
            } catch {
                logger.error("nux.tracks \(self.kept.experience, privacy: .public) not read: \(String(describing: error), privacy: .public)")
            }
        }
        if wrote.changed { stepped() }
    }

    /// Whether each track the session lists now has been captured: asked
    /// before the server's answer to a report is handed in, since that
    /// answer takes the reported tracks out of what the device keeps, and a
    /// track no disk holds is never handed again. Each not yet captured is
    /// handed now, after every capture handed before it. Inside no entry:
    /// the lane is held only to read the list.
    private func tracksCaptured() async throws -> Bool {
        guard let tracks else { return true }
        let listed = try await call(again: false) { session in (try session.tracks(), []) }
        guard !listed.isEmpty else { return true }
        let kept = kept
        return await withCheckedContinuation { settled in
            tracks.hand(listed, experience: kept.experience, person: kept.person) { settled.resume(returning: $0) }
        }
    }
}

/// Whether the task running now is inside an entry of a device's lane: a
/// request made there asserts, since an entry holds the session for one
/// call and never across a wait on the server.
enum NuxDeviceLane {
    @TaskLocal static var entered = false
}

/// Whether a device may still write its disk, whether what the disk is kept
/// for has been said beside it, and the bytes it last tried to write. The
/// host closes it as the device goes, before it keeps or prunes the disks: a
/// write in flight finishes first, and none comes after.
final class NuxDiskFence: @unchecked Sendable {
    private let lock = NSLock()
    /// The SHA-256 of the views the device's session opened, said beside
    /// its disk so a prune can read the disk's tracks first.
    private let views: String
    private var open = true
    private var described = false
    private var last: Data?
    /// The disk holds `last`.
    private var held = false

    init(views: String) {
        self.views = views
    }

    /// Write `bytes` as `kept` names, unless the fence is closed or they are
    /// the bytes last tried; the first time, what the disk is kept for is
    /// said beside it, and no write comes until that holds. `changed` when
    /// they were new, whether or not the write held: the session's state
    /// changed either way, and a write that failed is not tried again for
    /// the same bytes, so the step is counted once. `held` while the disk
    /// holds them.
    func write(_ bytes: Data, to disk: NuxDisk, as kept: NuxDisk.Kept) -> (changed: Bool, held: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return (false, false) }
        guard bytes != last else { return (false, held) }
        last = bytes
        held = false
        do {
            if !described {
                try disk.describe(kept, views: views)
                described = true
            }
            try disk.write(bytes, as: kept)
            held = true
        } catch {
            Logger(subsystem: "io.nuxie.sdk", category: "NuxDevice").error("""
                nux.disk \(kept.experience, privacy: .public) not written: \(String(describing: error), privacy: .public)
                """)
        }
        return (true, held)
    }

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }
}
#endif
