#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import NuxMachine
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
///   leaves are applied and shown ([`NuxMachineEdge.server(now:_:)`]);
///   otherwise the entry calls the session here, on the main actor. Giving
///   the session back is an entry too ([`recordOver(of:)`]): every entry
///   asked for before it runs on the edge, every one after it here.
/// - **What is true now**, where the person is, the connection and whether
///   the screen is clear, is the host's: the device reads it fresh each time
///   it tells the session ([`reconcile(_:)`]), as each walk reaches its
///   presence, as she leaves, as the session is lent or given back, and as
///   it is made again. The session takes the same value again as nothing
///   (`NuxMachineSession`).
/// - **Requests** are one slot for each kind: the ask (a newer ask
///   supersedes one still out, and that one's late answer is dropped),
///   reports (one post at a time, oldest first; a post asked for while one
///   waits joins it), the copy and the calls out (one at a time; a second
///   waits for the first and checks again). Each kind is safe to repeat at
///   the server, so nothing is cancelled when she leaves; the device's end
///   cancels everything. While a report's post is wanted or out the device
///   holds a background task ([`holdFinish()`]), so her leaving reaches the
///   server before the app is suspended.
/// - **The copy's gate** ([`admit(_:)`]) decides, for everything that comes
///   for the copy the session holds or the presenter that shows it, whether
///   it is applied now, held in order until the ask settles, or dropped (and
///   asked for again). The copy is asking from the moment an ask begins
///   until it settles, as the launch's ask settles for Q2: answered, failed,
///   or `askWait` passed; it is let go when the server says it is over.
///
/// After every call that delivers something, and after `reached` and `say`,
/// the session's disk is written again (`NuxMachineSession`, THE DEVICE AND THE
/// SERVER, step 1): by the edge after each of its deliveries, and here after
/// each call the device makes ([`keep(_:)`]). Each write that changed the
/// bytes is a step that may have left something unsaid, so the device says
/// it and posts what it said ([`stepped()`]).
///
/// The disk is written only once what it is kept for is said beside it
/// ([`PrimerDiskFence`]), and each write that holds hands the tracks the
/// session lists to the host's queue ([`PrimerTracks`]), whose capture runs in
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
final class PrimerDevice {
    /// Whose it is, which Experience and which plan: the file its disk is
    /// kept in, too.
    let kept: PrimerDisk.Kept
    /// The session, the lane's: made again from what the disk keeps when a
    /// fault ended the one before ([`renew()`]).
    private var session: NuxMachineSession
    private let openSession: @MainActor () throws -> NuxMachineSession
    private let transport: any PrimerTransport
    private let deviceSync: (any PrimerSyncChannel)?
    private let disk: PrimerDisk
    private let fence: PrimerDiskFence
    /// Where the tracks its session lists go ([`PrimerTracks`]): none for a
    /// host that queues none.
    private let tracks: PrimerTracks?
    /// Whether the person is in the app, as the host has it now.
    private let appHere: @MainActor () -> Bool
    /// The connection and whether the screen is clear, as the host has them
    /// now.
    private let worldNow: @MainActor () -> (online: Bool, clear: Bool)
    /// How long a record waits for the launch's ask before it runs anyway.
    private let askWait: TimeInterval
    /// The host's profile rounds, whose round rule decides which ask may wait
    /// on and take a held profile answer.
    private let rounds: PrimerProfileRounds?
    /// Distinct IDs currently authorized for this device's person under `deviceSync`.
    private let allowedDeviceDistinctIds: @MainActor () -> Set<String>
    /// Install UUID this device is bound to under `deviceSync` (prevents a session from
    /// posting reports across an install reset even if the distinct ID stays the same).
    private var boundDeviceInstallId: UUID?
    /// Reports already enqueued into `SyncStore` whose `session.taken(through:)` retirement
    /// has not yet run because the originating `sync(open:)` failed or left them pending.
    private struct PendingUnretiredReports {
        let sessionId: String
        let installId: UUID
        let through: UInt64
        let expectAnySyncItem: Bool
    }
    private var pendingUnretiredReports: PendingUnretiredReports?
    /// Identity of a force-dismissed copy whose local session faulted without clearing
    /// its held copy, suppressed from `have` so the dismissed copy is never re-advertised.
    private var dismissedCopyIdentity: (record: UInt64, generation: UInt32)?
    private let logger = Logger(subsystem: "io.nuxie.sdk", category: "PrimerDevice")

    /// Hears the copy the server gave a device that held none: the host
    /// begins a record from it and returns `true` if accepted. For `deviceSync`
    /// copies, also supplies the record's `(id, generation)` so the host can
    /// revalidate the queued copy before starting it.
    var onCopy: (@MainActor (Data, (id: UInt64, generation: UInt32)?) -> Bool)?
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
    private var edge: NuxMachineEdge?
    private weak var presenter: NuxMachineSheetPresenter?
    /// The entry that gives the session back, until it has run.
    private var handingBack: Task<Void, Never>?
    /// Whether the session has been told where she is: not before the
    /// launch's ask, as `order.rs` has it, unless she leaves first.
    private var hereTold = false
    /// The notices that she left or came back, as received and not yet
    /// told, oldest first, each with the moment it was received at, as a
    /// record's presenter keeps them ([`NuxMachinePresenceNotices`]). An
    /// author's `away` and `since` count from these moments, so a notice is
    /// told at its own, however late its telling comes: while the session
    /// is lent to a record whose presenter hears where she is, each is
    /// handed to the presenter as it is received; otherwise each is told at
    /// the next reconcile that tells where she is, in order.
    private var notices = NuxMachinePresenceNotices()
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
    private var askUnderWay = false
    /// The timer that settles the ask after `askWait`, while the copy is
    /// asking: one for the launch's ask and every ask after it.
    private var waited: Task<Void, Never>?
    /// Lock-protected delivery gate shared between `@MainActor` `PrimerDevice` and
    /// synchronous delivery-point checks inside `NuxMachineSheetPresenter`
    /// and `NuxMachineEdge` turns: holds `CopyStanding`, the monotonic
    /// `recordEpoch`, and the per-call `PrimerServerCallAttempts` state.
    private let deliveryGate = PrimerCallDeliveryGate()
    private var standing: CopyStanding {
        get { deliveryGate.standing }
        set { deliveryGate.standing = newValue }
    }
    private struct PostOutcome: Sendable {
        /// Whether the server acknowledged every unsaid report (allowing `POST /v1/call`).
        let serverAcknowledged: Bool
        /// Whether local track capture and `session.taken` also completed.
        let reportsRetired: Bool
        /// Install UUID on which reports were acknowledged (used to fence `POST /v1/call`).
        let installId: UUID?

        static let failed = PostOutcome(serverAcknowledged: false, reportsRetired: false, installId: nil)
        static let acknowledged = PostOutcome(serverAcknowledged: true, reportsRetired: true, installId: nil)

        static func acknowledged(installId: UUID) -> PostOutcome {
            PostOutcome(serverAcknowledged: true, reportsRetired: true, installId: installId)
        }
    }

    /// The last post asked for, and the one that has not begun yet, which a
    /// post asked for now joins.
    private var postTail: Task<PostOutcome?, Never>?
    private var postQueued: Task<PostOutcome?, Never>?
    /// The post that begins next says `reached` first.
    private var reachOwed = false
    /// Some post has reached the server this launch: until then a step
    /// leaves what it said for the walk's own post.
    private var reachedOnce = false
    /// The posts asked for and not yet over, and the background task held
    /// while any is.
    private var postsOut = 0
    private var finish: NuxMachineBackgroundTask?
    private var copyTail: Task<Void?, Never>?
    private var callsTail: Task<Void?, Never>?
    /// Scheduled follow-up polls for `POST /v1/call` responses that returned HTTP `202` (`Asked::Wait`).
    private var pendingCallRetries: [NuxMachineCallID: Task<Void, Never>] = [:]
    /// Calls currently being polled after receiving HTTP `202`, so transient poll failures keep polling.
    private var pendingCallPollActive: Set<NuxMachineCallID> = []
    /// Consecutive transient poll failure counts per call for bounded exponential backoff.
    private var pendingCallRetryCount: [NuxMachineCallID: Int] = [:]
    /// Calls whose proven offline settlement was dropped while `.asking` after
    /// the launch was refused: because `refused` stops further server walks,
    /// these are delivered locally once admission reopens (`.settled`).
    private var refusedOfflinePending: [NuxMachineCallID] = []

    /// Whether the launch's ask has settled: answered, not asked (a start
    /// it made is still unsaid, or the server refused this device), failed
    /// (no connection fails at once), or not answered within `askWait`.
    /// A newer ask that supersedes it settles it as it would have. Once
    /// settled it stays so.
    private(set) var asked = false
    /// Whether this device has actually admitted a live server answer into
    /// `session.answer(...)` (distinct from `asked`, which also becomes `true`
    /// when `askWait` expires, sync rejects, or the server refuses). Used by
    /// `PrimerHost` to fail closed on server-gated starts during outages or
    /// delayed syncs so entry actions never execute with empty server answers.
    package private(set) var hasLiveAnswer = false
    private final class LockedGeneration: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0

        func current() -> UInt64 { lock.withLock { value } }

        @discardableResult
        func bump() -> UInt64 {
            lock.withLock {
                value &+= 1
                return value
            }
        }
    }

    /// Monotonic generation bumped on every live-answer invalidation (421 region
    /// reset, identity reset, session renewal, or device teardown) so queued
    /// external/in-flight answers from an older epoch are rejected at the exact
    /// point of session delivery (`run(again:when:_:)`) and never admit `hasLiveAnswer`.
    private let liveAnswerGenerationBox = LockedGeneration()
    /// Current live-answer epoch token read by `PrimerHost` when admitting a
    /// server-gated start so mid-preparation invalidations defer execution.
    package var currentLiveAnswerGeneration: UInt64 { liveAnswerGenerationBox.current() }
    /// Highest `answersSyncSequence` already consumed by a prior session before
    /// `renew()`, preventing `SyncStore.applyFacts` from re-admitting a stale
    /// pre-renewal answer under a newer `stateSequence`. Reset on 421/identity
    /// resets where `SyncStore` resets `answersSyncSequence` back to 0.
    private var minimumFreshAnswerSyncSequence: UInt64 = 0
    /// Highest `stateSequence` at which a 421/identity reset cleared answers,
    /// allowing `askViaDeviceSync` to reject pre-invalidation snapshots without
    /// discarding valid launch answers on unrelated `applyFacts` updates.
    private var lastInvalidatedStateSequence: UInt64 = 0

    private var answerSequenceFloor: UInt64 {
        max(lastAppliedAnswer?.syncSequence ?? 0, minimumFreshAnswerSyncSequence)
    }
    /// Whether the device asks again at the next reconnect: no answer heard
    /// since one was owed.
    private var owesAsk = true
    /// Whether the server will not hear this person, with the code it said:
    /// shared by the devices of all her Experiences, so once it refuses one
    /// of them nothing more is sent for her this launch.
    private let refusal: PrimerRefusal
    private var refused: Bool { refusal.code != nil }
    /// Whether the device was let go: nothing more is called or written.
    private(set) var ended = false
    /// Stable report-deduplication identifier for the persisted session currently loaded
    /// in `session` (preserved across successful `session.restore`, freshly minted for
    /// any new session so report numbers from distinct sessions never collide).
    private var sessionId: String
    /// Last `(answersSyncSequence, answer)` handed into `session.answer` from `deviceSync`.
    private var lastAppliedAnswer: (syncSequence: UInt64, answer: SyncPlanAnswer)?
    /// Last live copy offered from `deviceSync` `records[].copy`.
    private var lastOfferedCopy: (id: UInt64, generation: UInt32, copy: Data)?
    /// Latest server record status observed for `kept.experience`, used to revalidate queued copies.
    private var latestServerRecord: (id: UInt64, generation: UInt32, alive: Bool)?
    /// Highest `SyncStateSnapshot.stateSequence` observed by this device.
    private var lastReceivedStateSequence: UInt64 = 0

    /// The device of `kept` over the plan of its publication: opened, given
    /// back what it kept on disk, and told the person's clock, the connection
    /// and whether the screen is clear as they are now. Its disk is written
    /// only once what it is kept for is said beside it, and the tracks its
    /// session lists go to `tracks` after each write. `refusal` is the
    /// person's, shared with her other devices. The launch's ask, and
    /// coming back's, take the answer `rounds` holds for `kept`
    /// first: none by default.
    convenience init(kept: PrimerDisk.Kept, plan: Data, transport: any PrimerTransport,
                     syncChannel: (any PrimerSyncChannel)? = nil,
                     deviceInstallId: UUID? = nil,
                     allowedDeviceDistinctIds: @escaping @MainActor () -> Set<String> = { [] },
                     disk: PrimerDisk, tracks: PrimerTracks?, refusal: PrimerRefusal, askWait: TimeInterval,
                     appHere: @escaping @MainActor () -> Bool,
                     worldNow: @escaping @MainActor () -> (online: Bool, clear: Bool),
                     rounds: PrimerProfileRounds? = nil) throws {
        let planHandle = try NuxMachinePlanHandle(plan: plan)
        try self.init(kept: kept, planHandle: planHandle, transport: transport,
                      syncChannel: syncChannel, deviceInstallId: deviceInstallId,
                      allowedDeviceDistinctIds: allowedDeviceDistinctIds,
                      disk: disk, tracks: tracks, refusal: refusal,
                      askWait: askWait, appHere: appHere, worldNow: worldNow, rounds: rounds)
    }

    convenience init(kept: PrimerDisk.Kept, planHandle: NuxMachinePlanHandle, transport: any PrimerTransport,
                     syncChannel: (any PrimerSyncChannel)? = nil,
                     deviceInstallId: UUID? = nil,
                     allowedDeviceDistinctIds: @escaping @MainActor () -> Set<String> = { [] },
                     disk: PrimerDisk, tracks: PrimerTracks?, refusal: PrimerRefusal, askWait: TimeInterval,
                     appHere: @escaping @MainActor () -> Bool,
                     worldNow: @escaping @MainActor () -> (online: Bool, clear: Bool),
                     rounds: PrimerProfileRounds? = nil) throws {
        try self.init(kept: kept,
                      openSession: { try planHandle.openSession() },
                      transport: transport, syncChannel: syncChannel, deviceInstallId: deviceInstallId,
                      allowedDeviceDistinctIds: allowedDeviceDistinctIds,
                      disk: disk, tracks: tracks, refusal: refusal,
                      askWait: askWait, appHere: appHere, worldNow: worldNow, rounds: rounds)
    }

    init(kept: PrimerDisk.Kept,
         openSession: @escaping @MainActor () throws -> NuxMachineSession,
         transport: any PrimerTransport, syncChannel: (any PrimerSyncChannel)? = nil,
         deviceInstallId: UUID? = nil,
         allowedDeviceDistinctIds: @escaping @MainActor () -> Set<String> = { [] },
         disk: PrimerDisk, tracks: PrimerTracks?, refusal: PrimerRefusal,
         askWait: TimeInterval, appHere: @escaping @MainActor () -> Bool,
         worldNow: @escaping @MainActor () -> (online: Bool, clear: Bool),
         rounds: PrimerProfileRounds? = nil) throws {
        self.kept = kept
        self.openSession = openSession
        self.transport = transport
        self.deviceSync = syncChannel
        self.boundDeviceInstallId = deviceInstallId
        self.allowedDeviceDistinctIds = allowedDeviceDistinctIds
        self.disk = disk
        self.tracks = tracks
        self.refusal = refusal
        self.askWait = askWait
        self.appHere = appHere
        self.worldNow = worldNow
        self.rounds = rounds
        let opened = try Self.opened(
            kept: kept,
            openSession: openSession,
            disk: disk,
            expectedInstallId: deviceSync != nil ? deviceInstallId : nil,
            world: worldNow(),
            logger: logger
        )
        self.session = opened.session
        self.sessionId = opened.sessionId
        self.fence = PrimerDiskFence(sessionId: opened.sessionId, installId: deviceInstallId)
    }

    /// A session opened by `openSession`, given back what the disk keeps
    /// for `kept`, and told the clock and `world`. Under `deviceSync`, restores
    /// persisted bytes only when the disk's `.about` matches `expectedInstallId`,
    /// preventing old-install reports from replaying after an install reset.
    private static func opened(
        kept: PrimerDisk.Kept,
        openSession: () throws -> NuxMachineSession,
        disk: PrimerDisk,
        expectedInstallId: UUID?,
        world: (online: Bool, clear: Bool),
        logger: Logger
    ) throws -> (session: NuxMachineSession, sessionId: String) {
        let session = try openSession()
        var resolvedSessionId: String?
        if let bytes = disk.read(kept) {
            let about = disk.readAbout(kept)
            let installMatches: Bool
            if let expectedInstallId {
                installMatches = (about?.installId == expectedInstallId)
            } else {
                installMatches = true
            }
            if installMatches {
                do {
                    try session.restore(bytes)
                    resolvedSessionId = about?.sessionId
                } catch {
                    logger.error("""
                        nux.disk \(kept.experience, privacy: .public) not taken back: \
                        \(String(describing: error), privacy: .public)
                        """)
                }
            } else {
                try? disk.remove(kept)
                logger.info("nux.disk \(kept.experience, privacy: .public) discarded: stored install does not match active install")
            }
        }
        let now = nuxieMachineNow()
        _ = try session.clock(PrimerClock(), now: now)
        _ = try session.online(world.online, now: now)
        _ = try session.clear(world.clear, now: now)
        return (session, resolvedSessionId ?? UUID().uuidString.lowercased())
    }

    // MARK: The host

    /// Walk the launch. Its ask settles once answered or failed, or once
    /// `askWait` has passed with neither: the walk goes on waiting for the
    /// answer, but a record no longer does, and runs on what the phone
    /// knows.
    func launch() {
        // Where she is as the launch opens: its first presence says since
        // when. The copy is asking already, so the gate holds it until the
        // ask settles, and the settle tells it.
        receive(here: appHere())
        let claimed = claimAsk()
        walk { device in
            guard await device.ask(claimed, fromProfile: true, reuseBootstrapAnswer: true) else { return }
            await device.serverPart()
        }
    }

    /// The person came back to the app (`here`) or left it. The notice is
    /// kept at once, with the moment it was received at, and told in order
    /// at that moment ([`notices`]) once the gate lets it through; one the
    /// same as the last received is not kept. Coming back begins its walk's
    /// ask, so the copy is asking from now, and the return waits for the
    /// ask to settle; it walks as a launch does from the ask on, and holds
    /// the background task again for a post still wanted. Leaving tells the
    /// session she is away at once, then posts what that leaves it to say;
    /// nothing under way is cut short.
    func presence(here: Bool) {
        guard !ended else { return }
        receive(here: here)
        if here { beginAsking() }
        if edge != nil, let presenter, presenter.hearsPresence, standing != .letGo,
           let last = hand(takeNotices(), to: presenter) {
            Task { await presenter.tellPresences(receivedAt: last) }
        }
        if here {
            holdFinish()
            let claimed = claimAsk()
            walk { device in
                guard await device.ask(claimed, fromProfile: true, reuseBootstrapAnswer: false) else { return }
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
                guard !device.askUnderWay, await device.ask(device.claimAsk(), fromProfile: false) else { return }
            }
            await device.serverPart()
        }
    }

    /// What the host says of the world changed. While a record's presenter
    /// hears it, the host tells it there, and the session is told again as
    /// it comes back; otherwise the device tells its session what is true
    /// now. Her clock is handed in again as it is said.
    func world(_ word: NuxMachineWorldWord) {
        guard !ended else { return }
        switch word {
        case .clock(let clock):
            spawnEntry { device in
                guard device.edge == nil, device.admit(.fact) == .now else { return }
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
                guard device.edge == nil, device.admit(.fact) == .now else { return }
                await device.reconciled(.world)
            }
        }
    }

    /// Wait until no edge holds the session, then settle the copy's gate and
    /// tell the session what is true now, so a record that `presenter` runs
    /// never starts with presence the device already knows to be stale. Any
    /// notice received after this and before [`lend(to:making:)`] is handed
    /// directly to `presenter` in [`lend(to:making:)`] before its start can
    /// run.
    func free(for presenter: NuxMachineSheetPresenter) async {
        while let handingBack {
            await handingBack.value
            if self.handingBack == handingBack { self.handingBack = nil }
        }
        guard !ended else { return }
        self.presenter = presenter
        await reconcile(.lending)
        guard !ended, self.presenter === presenter else { return }
        if session.told.here == false, presenter.presencesWaiting.last?.here != false {
            _ = presenter.receivePresence(here: false)
        }
    }

    /// Lend the session to the edge `making` makes of it, the edge of the
    /// record `presenter` runs, until the record is over
    /// ([`recordOver(of:)`]). Called once [`free(for:)`] has returned,
    /// between entries: every entry from now runs on that edge.
    ///
    /// A presenter is never started with presence the device already knows to
    /// be stale: what the device holds for it is handed over before its start
    /// can run, in one ordered step, instead of queued asynchronously behind
    /// the device's lane.
    func lend(to presenter: NuxMachineSheetPresenter,
              making: (NuxMachineSession) -> NuxMachineEdge) -> NuxMachineEdge {
        let edge = making(session)
        self.edge = edge
        self.presenter = presenter
        presenter.admitsWakes = { [weak self] in self.map { $0.admit(.wake) == .now } ?? true }
        // A record lent the session now runs on a copy begun since any ask
        // still out was made: that ask's answer is bound to the copy it
        // asked about and never reaches this one ([`ask()`]), and no copy
        // let go is held. Settle the gate and hand every held notice directly
        // to `presenter` now so `tellPresences` applies them in order before
        // `edge.start` runs.
        settleGateForStart()
        _ = hand(takeNotices(), to: presenter)
        return edge
    }

    /// The record `presenter` runs is over: when its edge holds the session,
    /// the edge closes and gives it back, in the lane, after every entry
    /// asked for before; then the session is made again if a fault ended
    /// it, and told what is true now. A record whose edge was already given
    /// back, or never lent, gives back nothing, so a later record's edge
    /// stays lent.
    func recordOver(of presenter: NuxMachineSheetPresenter?) {
        guard let edge, let presenter, presenter === self.presenter else { return }
        // From now nothing goes through the presenter: what is asked for
        // before the entry below still runs on the edge.
        let closeReason = presenter.closeReason ?? .cancelled
        self.presenter = nil
        handingBack = PrimerDeviceLane.$entered.withValue(false) {
            Task { [weak self] in
                try? await self?.lane { device in
                    try? await edge.close(reason: closeReason)
                    guard device.edge === edge else { return }
                    device.edge = nil
                    // The copy let go is gone with its edge: what the gate
                    // held from it is told to the session now.
                    if device.standing == .letGo { device.standing = .settled }
                    guard !device.ended else { return }
                    device.renewIfEnded()
                    if (try? device.session.recordOpen()) != true {
                        device.resetCallAttempts()
                    }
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
        invalidateLiveAnswer(requireNewerAnswerSequence: false)
        fence.close()
        let cancels = underWay.values
        underWay = [:]
        cancels.forEach { $0() }
        waited?.cancel()
        askOut = nil
        postQueued = nil
        resetCallAttempts()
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
    nonisolated func tracked() -> @Sendable ([NuxMachineTrack]) -> Void {
        let tracks = tracks
        let kept = kept
        return { listed in tracks?.hand(listed, experience: kept.experience, person: kept.person) }
    }

    /// Where an edge over this device's session posts a server-placed send's
    /// arrival bytes (`POST /nux`, kind `call_arrival`) and hands the answer
    /// through this device's admission gate (`admit(.askedReply)`). Captures
    /// the current `recordEpoch` so tasks queued from a closed or renewed
    /// record bail immediately without posting or mutating the new epoch.
    nonisolated func postServerCall() -> @Sendable (NuxMachineCallID, Data) async -> NuxMachineServerCallOutcome {
        let epoch = deliveryGate.recordEpoch
        return { [weak self] call, body in
            await self?.postCallArrival(call, body: body, epoch: epoch)
            return .handled
        }
    }

    /// Post `call`'s arrival bytes (`NuxMachineSession.callArrival`) to `POST /nux`
    /// as kind `call_arrival`, sharing one epoch-scoped per-call attempt state
    /// (`deliveryGate`) with `askAboutCallsNow`.
    ///
    /// - Reserves `call` and confirms it is still open on the session before
    ///   posting so a queued edge task that runs after a walk already settled
    ///   `call` (or after the record ended/renewed) posts nothing and leaves
    ///   zero entries behind.
    /// - No connection before any post, or already refused this launch: never
    ///   posted; settles `offline` only if no other attempt is in flight and
    ///   none has answered or may have reached the server.
    /// - Otherwise promotes the reservation to in-flight, posts `call_arrival`,
    ///   and feeds the reply through `applyCallOutcome`.
    private func postCallArrival(_ call: NuxMachineCallID, body: Data, epoch: UInt64) async {
        if let deviceSync {
            await postCallArrivalViaDeviceSync(call, epoch: epoch, deviceSync: deviceSync)
            return
        }
        guard !ended, deliveryGate.reserveAttempt(for: call, epoch: epoch) else { return }
        var reserved = true
        defer {
            if reserved { deliveryGate.cancelReservation(for: call, epoch: epoch) }
        }
        let stillOpen: Bool
        do {
            stillOpen = try await self.call(again: false) { session in
                do {
                    _ = try session.callArrival(for: call)
                    return (true, [])
                } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                    return (false, [])
                }
            }
        } catch {
            return
        }
        guard stillOpen, !ended, deliveryGate.recordEpoch == epoch,
              !deliveryGate.isSettled(call, epoch: epoch) else { return }
        if refused || !worldNow().online {
            reserved = false
            deliveryGate.cancelReservation(for: call, epoch: epoch)
            if deliveryGate.notPosted(for: call, epoch: epoch) == .offline {
                await handInOffline(call, epoch: epoch)
            }
            return
        }
        reserved = false
        guard deliveryGate.promoteReservation(for: call, epoch: epoch) else { return }
        enum PostedArrival: Sendable {
            case skippedBeforeSend
            case replied(PrimerReply)
        }
        let request = spawn { device -> PostedArrival in
            guard !Task.isCancelled, !device.ended, device.deliveryGate.isCurrent(epoch: epoch) else {
                return .skippedBeforeSend
            }
            return .replied(await device.send(.callArrival, body))
        }
        let result = await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
        guard case .replied(let reply) = result else {
            if case .skippedBeforeSend = result {
                let outcome = deliveryGate.cancelUnstartedAttempt(for: call, epoch: epoch)
                if !ended, deliveryGate.isCurrent(epoch: epoch),
                   outcome == .offline || (refused && deliveryGate.notPosted(for: call, epoch: epoch) == .offline) {
                    spawn { device in await device.handInOffline(call, epoch: epoch) }
                }
            } else {
                deliveryGate.abandonAttempt(for: call, epoch: epoch)
            }
            return
        }
        guard !ended, deliveryGate.recordEpoch == epoch else {
            deliveryGate.abandonAttempt(for: call, epoch: epoch)
            return
        }
        _ = await applyCallOutcome(call, reply: reply, wasArrival: true, epoch: epoch)
    }

    /// Increment `recordEpoch` and clear all tracked call-attempt state and
    /// pending refused-offline deliveries when a record closes, renews, or ends.
    private func resetCallAttempts() {
        for task in pendingCallRetries.values {
            task.cancel()
        }
        pendingCallRetries.removeAll()
        pendingCallPollActive.removeAll()
        pendingCallRetryCount.removeAll()
        deliveryGate.resetForNewEpoch()
        refusedOfflinePending.removeAll()
    }

    /// What its session was last told of where she is and the world.
    var told: NuxMachineTold { session.told }

    /// End the session as a host's own fault ends it, on the record that
    /// runs on it: for tests.
    func fault() async {
        guard admit(.fault) == .now else { return }
        do {
            try await call(again: false) { session in ((), try session.hostFault(.firstFrameDeadline)) }
        } catch {
            fail(error, doing: "a fault")
        }
    }

    /// Release any still-held machine copy matching `expected` after a fallback
    /// SDK `dismiss()` closed a non-dismissible sheet, so `have` stops advertising
    /// the dismissed copy without ever touching a replacement record.
    /// When `awaitPost` is `false`, the session copy is cleared before returning while
    /// the follow-up sync post runs asynchronously to avoid waiting behind an active
    /// `postTail` whose `/v1/sync` response triggered a preview swap.
    func releaseDismissedCopy(matching expected: NuxMachineHeldCopy, awaitPost: Bool = true) async {
        guard !ended, !refused else { return }
        do {
            let released = try await call(again: false) { session -> (Bool, [NuxMachineRow]) in
                guard let current = try session.heldCopy(),
                      current.record == expected.record,
                      current.generation == expected.generation else {
                    return (false, [])
                }
                return (true, try session.hostFault(.firstFrameDeadline))
            }
            if released {
                dismissedCopyIdentity = (record: expected.record, generation: expected.generation)
                await letGoIfDone()
                if deviceSync != nil {
                    if awaitPost {
                        _ = await post(reaching: false)
                    } else {
                        spawn { device in
                            _ = await device.post(reaching: false)
                        }
                    }
                }
            }
        } catch {
            fail(error, doing: "dismissing the copy")
        }
    }

    /// Run `body` holding the device's lane, so entries queued after it wait
    /// until `body` returns: for tests.
    func holdingLane(_ body: @escaping @Sendable @MainActor () async -> Void) async {
        try? await lane { _ in await body() }
    }

    /// Wait until any in-flight `askAboutCalls` walk finishes: for tests.
    func waitForCallsWalk() async {
        _ = await callsTail?.value
    }

    /// Number of report posts currently wanted or in flight: for tests.
    var postsInFlight: Int { postsOut }

    /// Number of call-attempt entries currently tracked: for tests.
    var trackedCallAttemptsCount: Int { deliveryGate.trackedAttemptsCount }

    /// Current monotonic record epoch for server-call attempt tracking: for tests.
    var currentRecordEpoch: UInt64 { deliveryGate.recordEpoch }

    // MARK: Walks

    /// Walk `body`, and `then` once it is over or will not run. Under way
    /// until then: the device's end cancels it.
    private func walk(then: @escaping @Sendable @MainActor (PrimerDevice) -> Void = { _ in },
                      _ body: @escaping @Sendable @MainActor (PrimerDevice) async -> Void) {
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
        let posted = await post(reaching: true)
        if deviceSync != nil {
            guard posted.serverAcknowledged else { return }
        } else {
            guard posted.reportsRetired else { return }
        }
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
    /// is dropped. Any other outcome settles the ask ([`askSettled()`]).
    /// The copy is asking from the start until then.
    ///
    /// The launch's ask and coming back's (`fromProfile`) first take the
    /// answer her profile request brought for this session, once that
    /// request has settled, and hand it in when the hand-in rule lets them
    /// ([`handIn(_:ticket:)`]): then nothing is posted. Otherwise they post
    /// the ask, as a reconnect's does.
    private struct ClaimedAsk: Sendable {
        let ticket: Int
        let round: PrimerProfileRounds.Ask?
    }

    /// Claim the next ask ticket, cancel any earlier ask request in flight,
    /// and register a new ask in `rounds` so any earlier waiting profile ask
    /// for this session is superseded immediately.
    private func claimAsk() -> ClaimedAsk {
        askTicket += 1
        let ticket = askTicket
        askOut?()
        askOut = nil
        askUnderWay = true
        let round = rounds?.ask(for: kept)
        return ClaimedAsk(ticket: ticket, round: round)
    }

    private func ask(
        _ claimed: ClaimedAsk,
        fromProfile: Bool,
        reuseBootstrapAnswer: Bool = false
    ) async -> Bool {
        if let deviceSync {
            return await askViaDeviceSync(
                claimed,
                deviceSync: deviceSync,
                reuseBootstrapAnswer: reuseBootstrapAnswer
            )
        }
        let ticket = claimed.ticket
        guard askTicket == ticket else { return false }
        defer { if askTicket == ticket { askUnderWay = false } }
        beginAsking()
        guard !refused else {
            askSettled()
            return true
        }
        // Owed until an answer is handed in: an ask that fails, or is not
        // answered, is asked again at the next reconnect.
        owesAsk = true
        if fromProfile, let roundAsk = claimed.round, let rounds {
            let held = await rounds.take(roundAsk)
            guard askTicket == ticket, !ended else { return false }
            if let held {
                if await handIn(held, ticket: ticket) {
                    guard askTicket == ticket else { return false }
                    owesAsk = false
                    markLiveAnswerAdmitted()
                    await letGoIfDone()
                    askSettled()
                    return true
                }
                guard askTicket == ticket else { return false }
                logger.info("nux.ask \(self.kept.experience, privacy: .public): the profile's answer is not for this ask; asked")
            }
        }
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
                guard device.admit(.answer(ticket: ticket)) == .now else { return false }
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
            markLiveAnswerAdmitted()
            // Whether the answer let the copy go is known before the ask
            // settles, so what the gate held is never told to a copy let
            // go.
            await letGoIfDone()
            askSettled()
            return true
        } catch {
            fail(error, doing: "the ask")
            guard askTicket == ticket else { return false }
            askSettled()
            return true
        }
    }

    /// Hand in `held`, the answer her profile request brought, as the
    /// answer to the ask with `ticket`, in one entry, if the rule lets it
    /// ([`PrimerProfileRounds.answers(_:plan:asksNow:)`]): the ask is
    /// the newest, and the session over this plan asks now, with the copy
    /// the request named, its bytes unchanged, or with no copy when the
    /// request named none. False when the rule refuses it or it could not
    /// be handed in: the device asks the server.
    private func handIn(_ held: PrimerProfileRounds.Held, ticket: Int) async -> Bool {
        guard !ended else { return false }
        let plan = kept.plan
        do {
            return try await lane { device -> Bool in
                guard device.admit(.answer(ticket: ticket)) == .now else { return false }
                return try await device.run(again: false) { session in
                    let asksNow = try session.askIfCurrent()
                    guard PrimerProfileRounds.answers(held, plan: plan, asksNow: asksNow) else { return (false, []) }
                    return (true, try session.answer(held.body))
                }
            }
        } catch {
            fail(error, doing: "the profile's answer")
            return false
        }
    }

    /// The live copy this session currently holds (`NuxMachineSession.heldCopy`),
    /// for `POST /v1/sync`'s `have` list.
    func heldCopyForSync() async -> NuxMachineHeldCopy? {
        guard !ended, !refused else { return nil }
        do {
            let current = try await call(again: false) { session in
                (try session.heldCopy(), [])
            }
            if let current, let dismissed = dismissedCopyIdentity {
                if current.record == dismissed.record && current.generation == dismissed.generation {
                    return nil
                }
                dismissedCopyIdentity = nil
            }
            return current
        } catch {
            fail(error, doing: "reading held copy for sync")
            return nil
        }
    }

    /// Clears the cached last-offered copy so a subsequent snapshot retries offering it
    /// (for example when a queued copy record could not start because no window was available).
    func clearLastOfferedCopy() {
        lastOfferedCopy = nil
    }

    /// Whether a queued server copy `(id, generation)` is still the live record reported
    /// by the latest `deviceSync` snapshot.
    func isQueuedCopyStillCurrent(id: UInt64, generation: UInt32) -> Bool {
        guard !ended, !refused, let latest = latestServerRecord else { return false }
        return latest.alive && latest.id == id && latest.generation == generation
    }

    private nonisolated static func heldCopyMatches(_ current: NuxMachineHeldCopy?, sent: HeldCopy?) -> Bool {
        switch (current, sent) {
        case (nil, nil):
            return true
        case let (cur?, sent?):
            return cur.record == sent.id
                && cur.generation == sent.generation
                && cur.entry == sent.entry
        default:
            return false
        }
    }

    private func acceptsDeviceIdentity(_ distinctId: String?) -> Bool {
        guard let distinctId else { return false }
        return allowedDeviceDistinctIds().contains(distinctId)
    }

    /// Receive an updated `SyncStateSnapshot` from `SyncCoordinator.stateUpdates`
    /// (for example after a `GET /v1/wait` wake or another walk's sync).
    func receiveSyncSnapshot(_ snapshot: SyncStateSnapshot) {
        guard let deviceSync, !ended, !refused, !snapshot.isTombstoned,
              snapshot.recordsSyncSequence.value > 0 || snapshot.answersSyncSequence > 0,
              snapshot.distinctId != nil, acceptsDeviceIdentity(snapshot.distinctId) else { return }
        guard snapshot.stateSequence >= lastReceivedStateSequence else { return }
        lastReceivedStateSequence = snapshot.stateSequence
        if snapshot.recordsSyncSequence.value > 0 {
            if let record = snapshot.records.first(where: { $0.experience == kept.experience }) {
                latestServerRecord = (id: record.id, generation: record.generation, alive: record.alive)
            } else {
                latestServerRecord = nil
            }
            // Region moves (421) and identity resets clear answers alongside
            // records (`answersSyncSequence == 0`, `answers.isEmpty`); drop
            // prior live-answer admission and bump the generation fence so
            // any previously queued answer cannot admit `hasLiveAnswer`.
            if snapshot.answersSyncSequence == 0 && snapshot.answers.isEmpty {
                lastInvalidatedStateSequence = max(lastInvalidatedStateSequence, snapshot.stateSequence)
                invalidateLiveAnswer(requireNewerAnswerSequence: false)
            }
        }
        let needsReportRetirement = pendingUnretiredReports != nil
        let answerGeneration = liveAnswerGenerationBox.current()
        let pendingAnswer: (planAnswer: SyncPlanAnswer, data: Data, sentHeld: HeldCopy?, syncSequence: UInt64, generation: UInt64)?
        if snapshot.answersSyncSequence > 0,
           !snapshot.answersOmittedHave,
           !snapshot.hasPendingReconciledSync.value,
           let planAnswer = snapshot.answers[kept.experience],
           planAnswer.plan == kept.plan,
           let answerData = planAnswer.answerData,
           !askUnderWay,
           snapshot.answersSyncSequence > answerSequenceFloor {
            pendingAnswer = (
                planAnswer: planAnswer,
                data: answerData,
                sentHeld: snapshot.answersHave[kept.experience],
                syncSequence: snapshot.answersSyncSequence,
                generation: answerGeneration
            )
        } else {
            pendingAnswer = nil
        }
        if needsReportRetirement {
            // Serialize report retirement and dedup pruning onto `postTail` (the same
            // serial queue as `postNowViaDeviceSync`) so a retry post cannot retain a
            // pre-retirement report list across a dedup prune.
            let before = postTail
            let next = spawn { device -> PostOutcome in
                _ = await before?.value
                await device.reconcilePendingAcknowledgedReports(deviceSync)
                if let pendingAnswer {
                    await device.applyExternalDeviceAnswer(
                        pendingAnswer.planAnswer,
                        data: pendingAnswer.data,
                        sentHeld: pendingAnswer.sentHeld,
                        syncSequence: pendingAnswer.syncSequence,
                        generation: pendingAnswer.generation
                    )
                }
                return .acknowledged
            }
            postTail = next
        } else if let pendingAnswer {
            spawn { device in
                await device.applyExternalDeviceAnswer(
                    pendingAnswer.planAnswer,
                    data: pendingAnswer.data,
                    sentHeld: pendingAnswer.sentHeld,
                    syncSequence: pendingAnswer.syncSequence,
                    generation: pendingAnswer.generation
                )
            }
        }
        if snapshot.recordsSyncSequence.value > 0 {
            let before = copyTail
            let next = spawn { device in
                await before?.value
                await device.takeCopy(from: snapshot)
            }
            copyTail = next
        }
    }

    /// Reconciles reports that were enqueued into `SyncStore` by an earlier failed
    /// post and later drained by another coordinator sync (such as a heartbeat).
    private func reconcilePendingAcknowledgedReports(_ deviceSync: any PrimerSyncChannel) async {
        guard !ended, !refused, let pending = pendingUnretiredReports else { return }
        do {
            let taken = try await deviceSync.areNuxReportsTaken(
                sessionId: pending.sessionId,
                experience: kept.experience,
                plan: kept.plan,
                through: pending.through,
                expectAnySyncItem: pending.expectAnySyncItem,
                ifInstallId: pending.installId
            )
            guard taken, !ended, !refused else { return }
            guard try await tracksCaptured() else { return }
            guard admit(.taken) == .now else { return }
            let retiredThrough = pending.through
            try await call(again: false) { session in ((), try session.taken(through: retiredThrough)) }
            if fence.isHeld {
                try? await deviceSync.pruneNuxReportDedup(
                    sessionId: pending.sessionId,
                    experience: kept.experience,
                    plan: kept.plan,
                    through: pending.through,
                    ifInstallId: pending.installId
                )
            }
            if let current = pendingUnretiredReports,
               current.sessionId == pending.sessionId,
               current.installId == pending.installId,
               current.through <= pending.through {
                pendingUnretiredReports = nil
            }
            await letGoIfDone()
        } catch {
            recordDeviceSyncRefusalIfNeeded(error)
            fail(error, doing: "reconciling acknowledged reports")
        }
    }

    private func applyExternalDeviceAnswer(
        _ planAnswer: SyncPlanAnswer,
        data: Data,
        sentHeld: HeldCopy?,
        syncSequence: UInt64,
        generation: UInt64
    ) async {
        guard !ended, !refused, !askUnderWay,
              liveAnswerGenerationBox.current() == generation,
              syncSequence > answerSequenceFloor else { return }
        do {
            let handedIn = try await lane { device -> Bool in
                guard !device.ended, !device.askUnderWay, device.standing == .settled,
                      device.liveAnswerGenerationBox.current() == generation,
                      syncSequence > device.answerSequenceFloor else { return false }
                let generationBox = device.liveAnswerGenerationBox
                let applied = try await device.run(
                    again: false,
                    when: { generationBox.current() == generation }
                ) { session, _ in
                    guard try session.askIfCurrent() != nil else { return (false, []) }
                    let currentHeld = try session.heldCopy()
                    guard Self.heldCopyMatches(currentHeld, sent: sentHeld) else { return (false, []) }
                    return (true, try session.answer(data))
                } ?? false
                guard applied, device.liveAnswerGenerationBox.current() == generation else { return false }
                device.lastAppliedAnswer = (syncSequence, planAnswer)
                device.minimumFreshAnswerSyncSequence = max(device.minimumFreshAnswerSyncSequence, syncSequence)
                device.owesAsk = false
                return true
            }
            guard handedIn, !ended, liveAnswerGenerationBox.current() == generation else { return }
            markLiveAnswerAdmitted(expectedGeneration: generation)
            await letGoIfDone()
        } catch {
            fail(error, doing: "an external sync answer")
        }
    }

    private func askViaDeviceSync(
        _ claimed: ClaimedAsk,
        deviceSync: any PrimerSyncChannel,
        reuseBootstrapAnswer: Bool
    ) async -> Bool {
        let ticket = claimed.ticket
        guard askTicket == ticket else { return false }
        defer { if askTicket == ticket { askUnderWay = false } }
        beginAsking()
        guard !refused else {
            askSettled()
            return true
        }
        owesAsk = true
        do {
            let askSnapshot: (askBytes: Data?, heldCopy: NuxMachineHeldCopy?) = try await call(again: true) { session in
                let bytes = try session.askIfCurrent()
                let held = bytes == nil ? nil : try session.heldCopy()
                return ((bytes, held), [])
            }
            guard let askBytes = askSnapshot.askBytes else {
                guard askTicket == ticket else { return false }
                askSettled()
                return true
            }
            guard askTicket == ticket else { return false }
            let open = appHere()
            var snapshot: SyncStateSnapshot
            var reusedExistingAnswer = false
            if reuseBootstrapAnswer, lastAppliedAnswer == nil {
                let existing = await deviceSync.currentState()
                guard askTicket == ticket else { return false }
                let existingHasUsableAnswer = !existing.isTombstoned
                    && existing.stateSequence > 0
                    && existing.stateSequence >= lastInvalidatedStateSequence
                    && existing.distinctId != nil
                    && acceptsDeviceIdentity(existing.distinctId)
                    && existing.answersSyncSequence > answerSequenceFloor
                    && !existing.answersOmittedHave
                    && !existing.hasPendingReconciledSync.value
                    && existing.answersReusableInCurrentForeground.value
                    && (!open || existing.answersWereOpen)
                    && (existing.answers[kept.experience].map { $0.plan == kept.plan && $0.answerData != nil } ?? false)
                    && Self.heldCopyMatches(askSnapshot.heldCopy, sent: existing.answersHave[kept.experience])
                if existingHasUsableAnswer {
                    snapshot = existing
                    reusedExistingAnswer = true
                } else {
                    snapshot = SyncStateSnapshot()
                }
            } else {
                snapshot = SyncStateSnapshot()
            }
            if !reusedExistingAnswer {
                let request = spawn { _ -> Result<SyncStateSnapshot, Error> in
                    do {
                        return .success(try await deviceSync.sync(open: open))
                    } catch {
                        return .failure(error)
                    }
                }
                askOut = { request.cancel() }
                let outcome = await request.value
                guard askTicket == ticket else {
                    logger.info("nux.ask \(self.kept.experience, privacy: .public): a superseded ask's answer is dropped")
                    return false
                }
                askOut = nil
                guard let outcome else {
                    askSettled()
                    return true
                }
                switch outcome {
                case .success(let synced):
                    snapshot = synced
                case .failure(let error):
                    recordDeviceSyncRefusalIfNeeded(error)
                    fail(error, doing: "the sync ask")
                    askSettled()
                    return true
                }
                guard !ended else { throw CancellationError() }
                // If we joined an earlier in-flight sync whose `have` predated our held copy,
                // or hit a `still_open` shortcut that omitted fresh answers or kept an older plan's
                // cached answer, run one forced full sync (`revision: nil`, bypassing single-flight
                // joining) so the server evaluates currency and held facts for this plan and copy.
                let hasUsableAnswerForPlan = snapshot.answers[kept.experience].map {
                    $0.plan == kept.plan && $0.answerData != nil
                } ?? false
                let needsFreshCurrencySync = !snapshot.isTombstoned
                    && !snapshot.answersOmittedHave
                    && snapshot.distinctId != nil
                    && acceptsDeviceIdentity(snapshot.distinctId)
                    && (
                        snapshot.answersSyncSequence <= answerSequenceFloor
                            || !hasUsableAnswerForPlan
                            || !Self.heldCopyMatches(askSnapshot.heldCopy, sent: snapshot.answersHave[kept.experience])
                    )
                if needsFreshCurrencySync {
                    let retry = spawn { _ -> Result<SyncStateSnapshot, Error> in
                        do {
                            return .success(try await deviceSync.sync(open: open, forceFullSync: true))
                        } catch {
                            return .failure(error)
                        }
                    }
                    askOut = { retry.cancel() }
                    let retryOutcome = await retry.value
                    guard askTicket == ticket else { return false }
                    askOut = nil
                    if case .success(let fresh)? = retryOutcome {
                        snapshot = fresh
                    } else if case .failure(let error)? = retryOutcome {
                        recordDeviceSyncRefusalIfNeeded(error)
                        fail(error, doing: "the sync ask retry")
                        askSettled()
                        return true
                    }
                    guard !ended else { throw CancellationError() }
                }
            }
            if !snapshot.isTombstoned,
               !snapshot.hasPendingReconciledSync.value,
               snapshot.stateSequence >= lastInvalidatedStateSequence,
               snapshot.distinctId != nil,
               acceptsDeviceIdentity(snapshot.distinctId),
               snapshot.answersSyncSequence > answerSequenceFloor,
               !snapshot.answersOmittedHave,
               let planAnswer = snapshot.answers[kept.experience],
               planAnswer.plan == kept.plan,
               let answerData = planAnswer.answerData {
                let sentHeld = snapshot.answersHave[kept.experience]
                let answerGeneration = liveAnswerGenerationBox.current()
                let handedIn = try await lane { device -> Bool in
                    guard device.liveAnswerGenerationBox.current() == answerGeneration,
                          snapshot.answersSyncSequence > device.answerSequenceFloor,
                          device.admit(.answer(ticket: ticket)) == .now else { return false }
                    let generationBox = device.liveAnswerGenerationBox
                    let applied = try await device.run(
                        again: false,
                        when: { generationBox.current() == answerGeneration }
                    ) { session, _ in
                        guard try session.askIfCurrent() == askBytes else { return (false, []) }
                        let currentHeld = try session.heldCopy()
                        guard Self.heldCopyMatches(currentHeld, sent: sentHeld) else { return (false, []) }
                        return (true, try session.answer(answerData))
                    } ?? false
                    return applied && device.liveAnswerGenerationBox.current() == answerGeneration
                }
                guard askTicket == ticket else { return false }
                guard handedIn, liveAnswerGenerationBox.current() == answerGeneration else {
                    logger.info("nux.ask \(self.kept.experience, privacy: .public): the copy changed while asked about; the answer is dropped")
                    askSettled()
                    return true
                }
                lastAppliedAnswer = (snapshot.answersSyncSequence, planAnswer)
                minimumFreshAnswerSyncSequence = max(minimumFreshAnswerSyncSequence, snapshot.answersSyncSequence)
                owesAsk = false
                markLiveAnswerAdmitted(expectedGeneration: answerGeneration)
                await letGoIfDone()
            } else if snapshot.answers[kept.experience] != nil,
                      snapshot.answers[kept.experience]?.plan != kept.plan {
                logger.info("nux.ask \(self.kept.experience, privacy: .public): ignoring answer for mismatched plan")
            }
            askSettled()
            return true
        } catch {
            fail(error, doing: "the ask")
            guard askTicket == ticket else { return false }
            askSettled()
            return true
        }
    }

    private func postNowViaDeviceSync(_ deviceSync: any PrimerSyncChannel) async -> PostOutcome {
        guard !refused, !ended else { return .failed }
        let reaching = reachOwed
        reachOwed = false
        do {
            let allowedIds = allowedDeviceDistinctIds()
            guard !allowedIds.isEmpty else { return .failed }
            let preInstall = await deviceSync.installState()
            if let boundInstall = boundDeviceInstallId {
                guard preInstall.installId == boundInstall else {
                    return .failed
                }
            } else {
                boundDeviceInstallId = preInstall.installId
                fence.updateInstallId(preInstall.installId)
            }
            guard !preInstall.isTombstoned, allowedIds.contains(preInstall.currentDistinctId) else {
                return .failed
            }
            let saids = try await call(again: true) { session in
                if reaching { try session.reached() }
                try session.say()
                return (try session.reportSaids(), [])
            }
            let activeSessionId = sessionId
            if reaching { reachedOnce = true }
            guard !saids.isEmpty else {
                await letGoIfDone()
                return .acknowledged(installId: preInstall.installId)
            }
            // Refuse to enqueue newly numbered reports unless `say()`'s session disk state
            // is durably held on disk; otherwise a process kill could restore an older disk
            // with the same `sessionId` and reuse report numbers for different bytes.
            guard fence.isHeld else {
                logger.error("nux.post \(self.kept.experience, privacy: .public): disk write not held after say(); refusing to enqueue unpersisted report numbers")
                return .failed
            }
            let orderedSaids = saids.sorted { $0.number < $1.number }
            var enqueuedAnySyncItem = false
            var acknowledgedPrefixMax: UInt64 = 0
            var hadOversizedReport = false
            for report in orderedSaids {
                guard !ended, !refused else { return .failed }
                let syncKind = report.kind.deviceSyncKind
                let currentAllowedIds = allowedDeviceDistinctIds()
                guard !currentAllowedIds.isEmpty else { return .failed }
                let saidExperience: String? = (syncKind == .word) ? nil : kept.experience
                let saidPlan: String?
                switch syncKind {
                case .start, .told, .saved, .note, .send, .ending:
                    saidPlan = kept.plan
                case .word, .opened:
                    saidPlan = nil
                }
                do {
                    _ = try await deviceSync.enqueueNuxReport(
                        sessionId: activeSessionId,
                        experience: kept.experience,
                        plan: kept.plan,
                        reportNumber: report.number,
                        kind: syncKind,
                        saidExperience: saidExperience,
                        saidPlan: saidPlan,
                        said: report.bytes,
                        ifInstallId: preInstall.installId,
                        ifDistinctIds: Array(currentAllowedIds)
                    )
                    enqueuedAnySyncItem = true
                    acknowledgedPrefixMax = report.number
                } catch SyncStoreError.payloadTooLarge(let bytes, let limit) {
                    // Never advance `session.taken(through:)` past a report rejected by the
                    // local size cap: flush and retire only the prefix before it, then report
                    // failure so the unaccepted report is not silently lost.
                    hadOversizedReport = true
                    logger.error("""
                        nux.post \(self.kept.experience, privacy: .public): report #\(report.number) exceeds local \
                        item cap (\(bytes) bytes > \(limit) limit); leaving unretired
                        """)
                    break
                }
            }
            guard acknowledgedPrefixMax > 0 else {
                return .failed
            }
            let nextPending = PendingUnretiredReports(
                sessionId: activeSessionId,
                installId: preInstall.installId,
                through: acknowledgedPrefixMax,
                expectAnySyncItem: enqueuedAnySyncItem
            )
            if let existing = pendingUnretiredReports,
               existing.sessionId == nextPending.sessionId,
               existing.installId == nextPending.installId {
                pendingUnretiredReports = PendingUnretiredReports(
                    sessionId: nextPending.sessionId,
                    installId: nextPending.installId,
                    through: max(existing.through, nextPending.through),
                    expectAnySyncItem: existing.expectAnySyncItem || nextPending.expectAnySyncItem
                )
            } else {
                pendingUnretiredReports = nextPending
            }
            _ = try await deviceSync.sync(open: appHere())
            guard !ended else { return .failed }
            let taken = try await deviceSync.areNuxReportsTaken(
                sessionId: activeSessionId,
                experience: kept.experience,
                plan: kept.plan,
                through: acknowledgedPrefixMax,
                expectAnySyncItem: enqueuedAnySyncItem,
                ifInstallId: preInstall.installId
            )
            guard taken else {
                logger.info("nux.post \(self.kept.experience, privacy: .public): enqueued reports not yet taken on install \(preInstall.installId.uuidString, privacy: .public)")
                return .failed
            }
            guard try await tracksCaptured() else {
                logger.info("nux.post \(self.kept.experience, privacy: .public): a track is not captured; retiring waits while server calls may proceed")
                return hadOversizedReport
                    ? .failed
                    : PostOutcome(serverAcknowledged: true, reportsRetired: false, installId: preInstall.installId)
            }
            guard admit(.taken) == .now else {
                return hadOversizedReport
                    ? .failed
                    : PostOutcome(serverAcknowledged: true, reportsRetired: false, installId: preInstall.installId)
            }
            let retiredPrefixMax = acknowledgedPrefixMax
            try await call(again: false) { session in ((), try session.taken(through: retiredPrefixMax)) }
            if let current = pendingUnretiredReports,
               current.sessionId == activeSessionId,
               current.installId == preInstall.installId,
               current.through <= retiredPrefixMax {
                pendingUnretiredReports = nil
            }
            // Only prune outbox dedup rows once the post-retirement session disk write is
            // durably held on disk; if disk write failed, keep dedup entries so a relaunch
            // from the older disk cannot re-enqueue already-acknowledged reports.
            if fence.isHeld {
                try? await deviceSync.pruneNuxReportDedup(
                    sessionId: activeSessionId,
                    experience: kept.experience,
                    plan: kept.plan,
                    through: acknowledgedPrefixMax,
                    ifInstallId: preInstall.installId
                )
            }
            await letGoIfDone()
            let latestSnapshot = await deviceSync.currentState()
            if !latestSnapshot.isTombstoned {
                receiveSyncSnapshot(latestSnapshot)
            }
            return hadOversizedReport ? .failed : .acknowledged(installId: preInstall.installId)
        } catch {
            recordDeviceSyncRefusalIfNeeded(error)
            fail(error, doing: "a sync post")
            return .failed
        }
    }

    private func takeCopy(from snapshot: SyncStateSnapshot) async {
        guard edge == nil, !ended, !refused, !snapshot.isTombstoned,
              !snapshot.hasPendingReconciledSync.value,
              snapshot.distinctId != nil, acceptsDeviceIdentity(snapshot.distinctId),
              snapshot.stateSequence >= lastReceivedStateSequence else { return }
        lastReceivedStateSequence = snapshot.stateSequence
        guard let record = snapshot.records.first(where: { $0.experience == kept.experience }),
              record.alive,
              let copyData = record.copyData,
              snapshot.answers[kept.experience]?.plan == kept.plan else {
            lastOfferedCopy = nil
            return
        }
        if let last = lastOfferedCopy,
           last.id == record.id && last.generation == record.generation && last.copy == copyData {
            return
        }
        do {
            guard !(try await call(again: true) { session in (try session.recordOpen(), []) }) else { return }
        } catch {
            fail(error, doing: "whether a copy is held")
            return
        }
        guard !ended, edge == nil,
              snapshot.stateSequence >= lastReceivedStateSequence,
              acceptsDeviceIdentity(snapshot.distinctId) else { return }
        if onCopy?(copyData, (id: record.id, generation: record.generation)) == true {
            lastOfferedCopy = (id: record.id, generation: record.generation, copy: copyData)
        }
    }

    @discardableResult
    private func postCallArrivalViaDeviceSync(
        _ call: NuxMachineCallID,
        epoch: UInt64,
        deviceSync: any PrimerSyncChannel
    ) async -> Bool {
        guard !ended, deliveryGate.reserveAttempt(for: call, epoch: epoch) else { return false }
        var reserved = true
        defer {
            if reserved { deliveryGate.cancelReservation(for: call, epoch: epoch) }
        }
        let arrival: NuxMachineCallArrivalJSON?
        do {
            arrival = try await self.call(again: false) { session in
                do {
                    return (try session.callArrivalJSON(for: call), [])
                } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                    return (nil, [])
                }
            }
        } catch {
            return false
        }
        guard let arrival, !ended, deliveryGate.recordEpoch == epoch,
              !deliveryGate.isSettled(call, epoch: epoch) else { return false }
        if refused || !worldNow().online {
            reserved = false
            deliveryGate.cancelReservation(for: call, epoch: epoch)
            if deliveryGate.notPosted(for: call, epoch: epoch) == .offline {
                await handInOffline(call, epoch: epoch)
            }
            return false
        }
        reserved = false
        guard deliveryGate.promoteReservation(for: call, epoch: epoch) else { return false }
        enum PostedArrival: Sendable {
            case skippedBeforeSend
            case replied(PrimerReply, retryAfter: TimeInterval?, isAcceptedPoll: Bool, isOfflineError: Bool)
        }
        let request = spawn { device -> PostedArrival in
            guard !Task.isCancelled, !device.ended, device.deliveryGate.isCurrent(epoch: epoch) else {
                return .skippedBeforeSend
            }
            let flushed = await device.post(reaching: false)
            guard !Task.isCancelled, !device.ended, device.deliveryGate.isCurrent(epoch: epoch) else {
                return .skippedBeforeSend
            }
            if let code = device.refusal.code {
                return .replied(.refused(code), retryAfter: nil, isAcceptedPoll: false, isOfflineError: false)
            }
            guard flushed.serverAcknowledged,
                  let installId = flushed.installId else {
                return .replied(
                    .later("nux.sync_pending"),
                    retryAfter: nil,
                    isAcceptedPoll: false,
                    isOfflineError: !device.worldNow().online
                )
            }
            let allowedIds = device.allowedDeviceDistinctIds()
            guard !allowedIds.isEmpty else {
                return .replied(.later("nux.identity_pending"), retryAfter: nil, isAcceptedPoll: false, isOfflineError: false)
            }
            let outcome = await device.sendDeviceCall(
                call,
                arrival: arrival,
                deviceSync: deviceSync,
                ifInstallId: installId,
                ifDistinctIds: allowedIds
            )
            return .replied(
                outcome.reply,
                retryAfter: outcome.retryAfter,
                isAcceptedPoll: outcome.isAcceptedPoll,
                isOfflineError: outcome.isOfflineError
            )
        }
        let result = await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
        if Task.isCancelled {
            pendingCallRetries.removeValue(forKey: call)?.cancel()
            pendingCallPollActive.remove(call)
            pendingCallRetryCount.removeValue(forKey: call)
            if case .skippedBeforeSend = result {
                _ = deliveryGate.cancelUnstartedAttempt(for: call, epoch: epoch)
            } else {
                deliveryGate.abandonAttempt(for: call, epoch: epoch)
            }
            return false
        }
        guard case .replied(let reply, let retryAfter, let isAcceptedPoll, let isOfflineError) = result else {
            if case .skippedBeforeSend = result {
                let outcome = deliveryGate.cancelUnstartedAttempt(for: call, epoch: epoch)
                if !ended, deliveryGate.isCurrent(epoch: epoch),
                   outcome == .offline || (refused && deliveryGate.notPosted(for: call, epoch: epoch) == .offline) {
                    spawn { device in await device.handInOffline(call, epoch: epoch) }
                }
            } else {
                deliveryGate.abandonAttempt(for: call, epoch: epoch)
            }
            return false
        }
        guard !ended, deliveryGate.recordEpoch == epoch else {
            deliveryGate.abandonAttempt(for: call, epoch: epoch)
            return false
        }
        let settled = await applyCallOutcome(call, reply: reply, wasArrival: true, epoch: epoch)
        handleDeviceCallPollFollowUp(
            call: call,
            reply: reply,
            retryAfter: retryAfter,
            isAcceptedPoll: isAcceptedPoll,
            isOfflineError: isOfflineError,
            epoch: epoch,
            deviceSync: deviceSync
        )
        return settled && !isAcceptedPoll
    }

    private func askAboutCallsViaDeviceSync(_ deviceSync: any PrimerSyncChannel) async {
        guard !refused else { return }
        let epoch = deliveryGate.recordEpoch
        do {
            let asks = try await call(again: true) { session in (try session.callAsks(), []) }
            guard !asks.isEmpty else { return }
            let flushed = await post(reaching: false)
            guard flushed.serverAcknowledged, let installId = flushed.installId else { return }
            for ask in asks {
                guard !ended, !refused, deliveryGate.recordEpoch == epoch else { return }
                let allowedIds = allowedDeviceDistinctIds()
                guard !allowedIds.isEmpty else { return }
                guard !deliveryGate.isSettled(ask.call, epoch: epoch) else { continue }
                guard deliveryGate.reserveAttempt(for: ask.call, epoch: epoch) else { continue }
                var reserved = true
                defer {
                    if reserved { deliveryGate.cancelReservation(for: ask.call, epoch: epoch) }
                }
                let arrival: NuxMachineCallArrivalJSON? = try await call(again: false) { session in
                    do {
                        return (try session.callArrivalJSON(for: ask.call), [])
                    } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                        return (nil, [])
                    }
                }
                guard !ended, !refused, deliveryGate.recordEpoch == epoch else { return }
                guard let arrival else { continue }
                reserved = false
                guard deliveryGate.promoteReservation(for: ask.call, epoch: epoch) else { continue }
                let posted = await sendDeviceCall(
                    ask.call,
                    arrival: arrival,
                    deviceSync: deviceSync,
                    ifInstallId: installId,
                    ifDistinctIds: allowedIds
                )
                guard !ended, deliveryGate.recordEpoch == epoch else {
                    deliveryGate.abandonAttempt(for: ask.call, epoch: epoch)
                    return
                }
                let shouldContinue = await applyCallOutcome(
                    ask.call,
                    reply: posted.reply,
                    wasArrival: true,
                    epoch: epoch
                )
                handleDeviceCallPollFollowUp(
                    call: ask.call,
                    reply: posted.reply,
                    retryAfter: posted.retryAfter,
                    isAcceptedPoll: posted.isAcceptedPoll,
                    isOfflineError: posted.isOfflineError,
                    epoch: epoch,
                    deviceSync: deviceSync
                )
                guard shouldContinue else {
                    return
                }
            }
        } catch {
            fail(error, doing: "the calls out")
        }
    }

    private func handleDeviceCallPollFollowUp(
        call: NuxMachineCallID,
        reply: PrimerReply,
        retryAfter: TimeInterval?,
        isAcceptedPoll: Bool,
        isOfflineError: Bool,
        epoch: UInt64,
        deviceSync: any PrimerSyncChannel
    ) {
        if ended || refused || deliveryGate.recordEpoch != epoch || deliveryGate.isSettled(call, epoch: epoch) {
            pendingCallPollActive.remove(call)
            pendingCallRetryCount.removeValue(forKey: call)
            pendingCallRetries.removeValue(forKey: call)?.cancel()
            return
        }
        if isOfflineError || !worldNow().online {
            pendingCallPollActive.remove(call)
            pendingCallRetryCount.removeValue(forKey: call)
            pendingCallRetries.removeValue(forKey: call)?.cancel()
            return
        }
        if isAcceptedPoll, let retryAfter {
            pendingCallPollActive.insert(call)
            pendingCallRetryCount[call] = 0
            scheduleDeviceCallRetry(call, delay: retryAfter, epoch: epoch, deviceSync: deviceSync)
            return
        }
        switch reply {
        case .later:
            let attempt = pendingCallRetryCount[call, default: 0]
            if attempt < 5 {
                pendingCallRetryCount[call] = attempt + 1
                let backoff = min(30.0, pow(2.0, Double(attempt)))
                let delay = max(backoff, retryAfter ?? 0)
                scheduleDeviceCallRetry(call, delay: delay, epoch: epoch, deviceSync: deviceSync)
            } else {
                pendingCallPollActive.remove(call)
                pendingCallRetryCount.removeValue(forKey: call)
            }
        case .refused, .faulted, .answer, .notCurrent:
            pendingCallPollActive.remove(call)
            pendingCallRetryCount.removeValue(forKey: call)
        }
    }

    private func scheduleDeviceCallRetry(
        _ call: NuxMachineCallID,
        delay: TimeInterval,
        epoch: UInt64,
        deviceSync: any PrimerSyncChannel
    ) {
        guard !ended, !refused, deliveryGate.recordEpoch == epoch,
              !deliveryGate.isSettled(call, epoch: epoch) else { return }
        let clamped = max(0.05, min(delay, 60.0))
        let nanos = UInt64(clamped * 1_000_000_000)
        pendingCallRetries[call]?.cancel()
        pendingCallRetries[call] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.pendingCallRetries.removeValue(forKey: call)
            guard !self.ended, !self.refused,
                  self.deliveryGate.recordEpoch == epoch,
                  !self.deliveryGate.isSettled(call, epoch: epoch) else { return }
            let settled = await self.postCallArrivalViaDeviceSync(call, epoch: epoch, deviceSync: deviceSync)
            if settled, !self.ended, !self.refused, self.deliveryGate.recordEpoch == epoch {
                self.walk { await $0.askAboutCallsViaDeviceSync(deviceSync) }
            }
        }
    }

    private func sendDeviceCall(
        _ call: NuxMachineCallID,
        arrival: NuxMachineCallArrivalJSON,
        deviceSync: any PrimerSyncChannel,
        ifInstallId: UUID,
        ifDistinctIds: Set<String>
    ) async -> (reply: PrimerReply, retryAfter: TimeInterval?, isAcceptedPoll: Bool, isOfflineError: Bool) {
        assert(!PrimerDeviceLane.entered, "a request was made from inside a lane entry")
        if let code = refusal.code { return (.refused(code), nil, false, false) }
        let callId = SyncCallId(record: call.record, generation: call.generation, counter: call.counter)
        do {
            let response = try await deviceSync.callServer(
                experience: kept.experience,
                callId: callId,
                send: arrival.send,
                argumentsJSON: arrival.argumentsJSON,
                ifInstallId: ifInstallId,
                ifDistinctIds: Array(ifDistinctIds)
            )
            guard let askedData = response.askedData else {
                return (.later("nux.call_malformed_asked"), nil, false, false)
            }
            let retryAfter: TimeInterval? = response.isRunning ? (response.retryAfter ?? 1.0) : nil
            return (.answer(askedData), retryAfter, response.isRunning, false)
        } catch let error as NuxieSyncApiError {
            let retryAfter: TimeInterval?
            switch error {
            case .rateLimited(let delay, _), .serviceUnavailable(let delay, _):
                retryAfter = delay
            default:
                retryAfter = nil
            }
            return (
                mapNuxieSyncApiErrorToNuxReply(error),
                retryAfter,
                false,
                Self.isOfflineNetworkError(error)
            )
        } catch let error as SyncCoordinatorError {
            return (mapSyncCoordinatorErrorToNuxReply(error), nil, false, false)
        } catch {
            return (.later(String(describing: error)), nil, false, Self.isOfflineNetworkError(error))
        }
    }

    /// Returns `true` when `error` proves the device is offline or the host is
    /// unreachable before transmission (`UNIV-7193`), so callers skip retry
    /// backoff instead of spinning while offline. Note: `NSURLErrorNetworkConnectionLost`
    /// (`-1005`) is intentionally excluded because it can fire after a durable
    /// request already reached the server.
    package nonisolated static func isOfflineNetworkError(_ error: any Error) -> Bool {
        if let apiError = error as? NuxieSyncApiError {
            if case .transportError(let message) = apiError {
                let lowered = message.lowercased()
                return lowered.contains("offline")
                    || lowered.contains("not connected to the internet")
                    || lowered.contains("data is not allowed")
                    || lowered.contains("cannot find host")
                    || lowered.contains("cannot connect to host")
                    || lowered.contains("dns")
            }
            return false
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorInternationalRoamingOff:
                return true
            default:
                return false
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isOfflineNetworkError(underlying)
        }
        return false
    }

    private func recordDeviceSyncRefusalIfNeeded(_ error: any Error) {
        if let apiError = error as? NuxieSyncApiError {
            switch apiError {
            case .unauthorized:
                refusal.refuse("unauthorized")
            case .gone:
                refusal.refuse("gone")
            case .previewSessionEnded(let reason, _):
                refusal.refuse("preview_session_ended:\(reason.rawValue)")
            default:
                break
            }
        } else if let syncError = error as? SyncCoordinatorError, syncError == .tombstoned {
            refusal.refuse("gone")
        }
    }

    private func mapNuxieSyncApiErrorToNuxReply(_ error: NuxieSyncApiError) -> PrimerReply {
        switch error {
        case .unauthorized:
            refusal.refuse("unauthorized")
            return .refused("unauthorized")
        case .signedInCustomerRequired(let message):
            return .faulted("signed_in_customer_required: \(message)")
        case .identityProofRequired(let message):
            return .later("identity_proof_required: \(message)")
        case .invalidIdentityProof(let message):
            return .later("invalid_identity_proof: \(message)")
        case .customDataAccessDenied(let message):
            return .faulted("sdk_custom_record_access_denied: \(message)")
        case .draftSnapshotUnavailable(_, let message):
            return .later("draft_snapshot_unavailable: \(message)")
        case .gone:
            refusal.refuse("gone")
            return .refused("gone")
        case .previewSessionEnded(let reason, _):
            refusal.refuse("preview_session_ended:\(reason.rawValue)")
            return .refused("preview_session_ended:\(reason.rawValue)")
        case .previewOverrideDisabled(let message):
            return .faulted("preview_override_disabled: \(message)")
        case .previewSessionRequired(let message):
            return .faulted("preview_session_required: \(message)")
        case .draftBuildRequired(let message):
            return .later("draft_build_required: \(message)")
        case .badRequest(let message):
            return .faulted("bad_request: \(message)")
        case .payloadTooLarge(let message):
            return .faulted("payload_too_large: \(message)")
        case .conflict(let message, _, _):
            return .later("conflict: \(message)")
        case .syncFirstRequired(let message):
            return .later("sync_first: \(message)")
        case .syncGap(_, let message):
            return .later("sync_gap: \(message)")
        case .moved(_, _, let message):
            return .later("moved: \(message)")
        case .notFound(let message):
            return .later("not_found: \(message)")
        case .rateLimited(_, let message):
            return .later("rate_limited: \(message)")
        case .serviceUnavailable(_, let message):
            return .later("service_unavailable: \(message)")
        case .timeout:
            return .later("timeout")
        case .invalidURL:
            return .later("invalid_url")
        case .invalidResponse:
            return .later("invalid_response")
        case .decodingError(let message):
            return .later("decoding_error: \(message)")
        case .transportError(let message):
            return .later("transport_error: \(message)")
        case .httpError(let statusCode, let message, _):
            if (400..<500).contains(statusCode) && statusCode != 429 && statusCode != 404 && statusCode != 409 {
                return .faulted("http_\(statusCode): \(message)")
            }
            return .later("http_\(statusCode): \(message)")
        }
    }

    private func mapSyncCoordinatorErrorToNuxReply(_ error: SyncCoordinatorError) -> PrimerReply {
        switch error {
        case .tombstoned:
            refusal.refuse("gone")
            return .refused("gone")
        case .installResetInFlight:
            return .later("install_reset_in_flight")
        case .identityChangedInFlight:
            return .later("identity_changed_in_flight")
        }
    }

    /// The ask the session would post now, when it asks with a copy: what a
    /// profile request names for it. None when it asks nothing, asks with
    /// no copy, or cannot be called.
    func askingWithCopy() async -> Data? {
        guard !ended, !refused else { return nil }
        do {
            return try await call(again: false) { session -> (Data?, [NuxMachineRow]) in
                guard let bytes = try session.askIfCurrent(),
                      PrimerProfileRounds.askCarriesCopy(bytes) == true
                else {
                    return (nil, [])
                }
                return (bytes, [])
            }
        } catch {
            fail(error, doing: "the ask for a profile request")
            return nil
        }
    }

    /// The copy is asking from now, if it was not: the timer that settles
    /// the ask after `askWait` begins. The launch's ask and every ask after
    /// it hold for the same wait, on this one timer.
    private func beginAsking() {
        guard !ended, standing != .asking || waited == nil else { return }
        standing = .asking
        waited?.cancel()
        let wait = askWait
        waited = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.askSettled()
        }
    }

    /// The ask settled: answered, failed, not asked, or not answered within
    /// `askWait`. The copy is no longer asking, the launch's ask has settled
    /// for Q2 ([`asked`]), and what the gate held is let through, in order
    /// ([`release()`]). Settling again changes nothing but lets through what
    /// was held since.
    private func invalidateLiveAnswer(requireNewerAnswerSequence: Bool) {
        liveAnswerGenerationBox.bump()
        hasLiveAnswer = false
        if requireNewerAnswerSequence {
            minimumFreshAnswerSyncSequence = max(
                minimumFreshAnswerSyncSequence,
                lastAppliedAnswer?.syncSequence ?? 0
            )
        } else {
            minimumFreshAnswerSyncSequence = 0
        }
        lastAppliedAnswer = nil
    }

    private func markLiveAnswerAdmitted(expectedGeneration: UInt64? = nil) {
        guard !ended else { return }
        if let expectedGeneration, liveAnswerGenerationBox.current() != expectedGeneration {
            return
        }
        let becameLive = !hasLiveAnswer
        hasLiveAnswer = true
        if becameLive && asked {
            onAsked?()
        }
    }

    private func askSettled() {
        guard !ended else { return }
        waited?.cancel()
        waited = nil
        if standing == .asking { standing = .settled }
        if !asked {
            asked = true
            onAsked?()
        }
        release()
    }

    /// Let through what the gate held, as an entry in the lane asked for
    /// now, before any entry the walk asks for after its ask: each notice
    /// waiting is told at its own moment, oldest first, and the record's
    /// presenter delivers the wakes it held.
    private func release() {
        guard !ended else { return }
        _ = queued { device in await device.reconciled(.released) }
        if standing == .settled, !refusedOfflinePending.isEmpty {
            spawn { device in await device.drainRefusedOffline() }
        }
    }

    /// Settle the copy's gate for a record starting on this device without
    /// canceling a launch ask's wait timer if the launch has not settled yet.
    private func settleGateForStart() {
        if standing != .settled { standing = .settled }
        if asked {
            waited?.cancel()
            waited = nil
        }
    }

    /// Say everything the device has still to say, after `reached` when it
    /// is `reaching` the server on a walk, and post each report, oldest
    /// first, one per request, handing each answer to `taken`. One post at
    /// a time; a post asked for while one waits to begin joins it. True
    /// once every report was taken.
    @discardableResult
    private func post(reaching: Bool) async -> PostOutcome {
        postsOut += 1
        holdFinish()
        defer {
            postsOut -= 1
            holdFinish()
        }
        if reaching { reachOwed = true }
        if let postQueued { return await postQueued.value ?? .failed }
        let before = postTail
        let next = spawn { device -> PostOutcome in
            _ = await before?.value
            // Begun: a post asked for from now waits for this one.
            device.postQueued = nil
            return await device.postNow()
        }
        postQueued = next
        postTail = next
        return await next.value ?? .failed
    }

    private func postNow() async -> PostOutcome {
        if let deviceSync {
            return await postNowViaDeviceSync(deviceSync)
        }
        guard !refused, !ended else { return .failed }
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
                        return .failed
                    }
                    guard admit(.taken) == .now else { return .failed }
                    try await call(again: false) { session in ((), try session.taken(taken)) }
                case .notCurrent, .later, .faulted, .refused:
                    // A not-current answer owes the ask ([`send(_:_:)`]).
                    return .failed
                }
            }
            await letGoIfDone()
            return .acknowledged
        } catch {
            fail(error, doing: "a post")
            return .failed
        }
    }

    /// Hold the background task while a post is wanted or out, begun again
    /// when the system took it back and one still is; let it go once none
    /// is.
    private func holdFinish() {
        if postsOut > 0, !ended {
            if finish?.held != true { finish = NuxMachineBackgroundTask(named: "nuxie.nux.post") }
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
        if let deviceSync {
            let snapshot = await deviceSync.currentState()
            await takeCopy(from: snapshot)
            return
        }
        guard edge == nil, !refused else { return }
        do {
            guard !(try await call(again: true) { session in (try session.recordOpen(), []) }) else { return }
        } catch {
            fail(error, doing: "whether a copy is held")
            return
        }
        guard case .answer(let copy) = await send(.takeCopy, Data()) else { return }
        _ = onCopy?(copy, nil)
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
        if let deviceSync {
            await askAboutCallsViaDeviceSync(deviceSync)
            return
        }
        guard !refused else { return }
        let epoch = deliveryGate.recordEpoch
        do {
            let asks = try await call(again: true) { session in (try session.callAsks(), []) }
            for ask in asks {
                guard !ended, !refused, deliveryGate.recordEpoch == epoch else { return }
                guard !deliveryGate.isSettled(ask.call, epoch: epoch) else { continue }
                let wasArrival = deliveryGate.nextRequestKind(for: ask.call) == .callArrival
                let posted: PrimerReply
                if !wasArrival {
                    guard deliveryGate.beginAttempt(for: ask.call, epoch: epoch) else { continue }
                    posted = await send(.askAboutCall, ask.bytes)
                } else {
                    // Order rule (`Outcomes::asked` on the server): never post
                    // `ask_about_call` before `call_arrival` has been taken by
                    // the server, or the server marks the call refused
                    // permanently. Posting `call_arrival` again is safe
                    // (`Arrived::Again`).
                    //
                    // Reserve before awaiting `callArrival` so a concurrent
                    // settlement keeps a `.settled` tombstone across the await
                    // instead of pruning and letting this walk resurrect the call.
                    guard deliveryGate.reserveAttempt(for: ask.call, epoch: epoch) else { continue }
                    var reserved = true
                    defer {
                        if reserved { deliveryGate.cancelReservation(for: ask.call, epoch: epoch) }
                    }
                    let arrival: Data? = try await call(again: false) { session in
                        do {
                            return (try session.callArrival(for: ask.call), [])
                        } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                            return (nil, [])
                        }
                    }
                    guard !ended, !refused, deliveryGate.recordEpoch == epoch else { return }
                    guard let arrival else { continue }
                    reserved = false
                    guard deliveryGate.promoteReservation(for: ask.call, epoch: epoch) else { continue }
                    posted = await send(.callArrival, arrival)
                }
                guard !ended, deliveryGate.recordEpoch == epoch else {
                    deliveryGate.abandonAttempt(for: ask.call, epoch: epoch)
                    return
                }
                guard await applyCallOutcome(ask.call, reply: posted, wasArrival: wasArrival, epoch: epoch) else {
                    return
                }
            }
        } catch {
            fail(error, doing: "the calls out")
        }
    }

    /// Apply one attempt's reply through `deliveryGate` (the one decision rule
    /// shared by `postCallArrival` and `askAboutCallsNow`). Returns `true` to
    /// continue a walk to the next call, or `false` to stop the walk.
    @discardableResult
    private func applyCallOutcome(
        _ call: NuxMachineCallID,
        reply: PrimerReply,
        wasArrival: Bool,
        epoch: UInt64
    ) async -> Bool {
        guard !ended, deliveryGate.recordEpoch == epoch else { return false }
        switch deliveryGate.finishAttempt(for: call, outcome: NuxMachineServerCallOutcome(reply),
                                          wasArrival: wasArrival, epoch: epoch) {
        case .answer(let bytes):
            return await handInAsked(call, answer: bytes, epoch: epoch)
        case .handled:
            return !refused && deliveryGate.recordEpoch == epoch
        case .keepOut:
            return false
        case .offline:
            await handInOffline(call, epoch: epoch)
            return false
        }
    }

    /// Deliver `Asked` bytes for `call` to the session through the copy's
    /// admission gate (`admit(.askedReply)`) and epoch guard. Used by both
    /// `postCallArrival` and `askAboutCallsNow` so admission and epoch are
    /// checked at the point of delivery, after waiting on the presenter lane
    /// and inside the edge turn right before calling `session.asked`. Returns
    /// `false` when dropped or on failure.
    private func handInAsked(_ call: NuxMachineCallID, answer: Data, epoch: UInt64) async -> Bool {
        do {
            let handed = try await lane { device -> NuxMachineAsked?? in
                guard device.deliveryGate.canDeliverAsked(epoch: epoch) else { return nil }
                let gate = device.deliveryGate
                return try await device.run(again: false, when: {
                    gate.canDeliverAsked(epoch: epoch)
                }) { session, now in
                    do {
                        let asked = try session.asked(call, answer: answer, now: now)
                        if asked.answered == .replied {
                            gate.settled(call, epoch: epoch)
                        }
                        return (asked.answered, asked.rows)
                    } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                        gate.settled(call, epoch: epoch)
                        return (.replied, [])
                    } catch NuxMachineError.bytesRefused {
                        return (.offline, [])
                    }
                }
            }
            guard !ended, deliveryGate.recordEpoch == epoch else { return false }
            guard let outcome = handed else {
                logger.info("nux.asked \(self.kept.experience, privacy: .public): the copy is asking; asked again later")
                return false
            }
            switch outcome {
            case .replied:
                deliveryGate.settled(call, epoch: epoch)
            case .offline:
                // It never arrived: reopen `.answered` -> `.unproven` BEFORE
                // calling `handInOffline` so that if `.asking` drops the
                // delivery while `refused` is latched, `handInOffline` sees
                // the call as eligible and retains it in `refusedOfflinePending`.
                logger.info("nux.asked \(self.kept.experience, privacy: .public): a send never arrived")
                deliveryGate.reopen(call, epoch: epoch)
                await handInOffline(call, epoch: epoch)
            case nil:
                // Too much unsaid: the answer was handed in, what it made of it
                // is not known; asked again at the next walk.
                logger.info("nux.asked \(self.kept.experience, privacy: .public): outcome unknown, too much unsaid")
            case .waits:
                break
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            fail(error, doing: "the calls out")
            return false
        }
    }

    /// Deliver `NuxMachineEdge.offline` for `call` through the delivery gate:
    /// checks `admit(.askedReply)`, `recordEpoch`, and that `call` is still
    /// eligible for offline settlement (`notPosted == .offline`) before waiting
    /// on the presenter lane and edge turn, then atomically claims settlement
    /// under the lock via `claimOfflineDelivery` right before `session.reply`
    /// so no concurrent `promoteReservation` can race past it. Returns `true`
    /// when delivered to the session, `false` when dropped or failed.
    @discardableResult
    private func handInOffline(_ call: NuxMachineCallID, epoch: UInt64) async -> Bool {
        do {
            let delivered = try await lane { device -> Bool in
                guard device.deliveryGate.canDeliverOffline(call: call, epoch: epoch) else { return false }
                let gate = device.deliveryGate
                let ran: Bool? = try await device.run(again: false, when: {
                    gate.canDeliverOffline(call: call, epoch: epoch)
                }) { session, now in
                    guard gate.claimOfflineDelivery(for: call, epoch: epoch) else { return (false, []) }
                    do {
                        return (true, try session.reply(call, .failure(NuxMachineEdge.offline), now: now))
                    } catch NuxMachineError.unknownCall, NuxMachineError.noRecord {
                        return (true, [])
                    }
                }
                return ran == true
            }
            guard !ended, deliveryGate.recordEpoch == epoch else { return false }
            if delivered {
                refusedOfflinePending.removeAll { $0 == call }
            } else {
                logger.info("nux.asked \(self.kept.experience, privacy: .public): offline reply dropped at delivery gate")
                if refused, deliveryGate.notPosted(for: call, epoch: epoch) == .offline {
                    if !refusedOfflinePending.contains(call) {
                        refusedOfflinePending.append(call)
                    }
                    if standing == .settled {
                        spawn { device in await device.drainRefusedOffline() }
                    }
                }
            }
            return delivered
        } catch is CancellationError {
            return false
        } catch {
            fail(error, doing: "an offline reply to a call")
            return false
        }
    }

    /// Deliver retained local offline settlements once admission reopens after
    /// an ask settles on a refused launch.
    private func drainRefusedOffline() async {
        let epoch = deliveryGate.recordEpoch
        while !ended, deliveryGate.recordEpoch == epoch, standing == .settled, !refusedOfflinePending.isEmpty {
            let pending = refusedOfflinePending
            refusedOfflinePending.removeAll()
            for (index, call) in pending.enumerated() {
                guard !ended, deliveryGate.recordEpoch == epoch, standing == .settled else {
                    if deliveryGate.recordEpoch == epoch {
                        for remaining in pending[index...]
                            where deliveryGate.notPosted(for: remaining, epoch: epoch) == .offline
                            && !refusedOfflinePending.contains(remaining) {
                            refusedOfflinePending.append(remaining)
                        }
                    }
                    return
                }
                guard deliveryGate.notPosted(for: call, epoch: epoch) == .offline else { continue }
                let delivered = await handInOffline(call, epoch: epoch)
                if !delivered, deliveryGate.recordEpoch == epoch, standing != .settled {
                    for remaining in pending[(index + 1)...]
                        where deliveryGate.notPosted(for: remaining, epoch: epoch) == .offline
                        && !refusedOfflinePending.contains(remaining) {
                        refusedOfflinePending.append(remaining)
                    }
                    return
                }
            }
        }
    }

    /// The copy a record ran on was let go once the server heard its ending
    /// or answered it is not current: the copy is let go, so the gate tells
    /// it nothing more, and the host ends that record.
    private func letGoIfDone() async {
        guard presenter != nil else { return }
        do {
            if !(try await call(again: false, { session in (try session.recordOpen(), []) })) {
                if edge != nil { standing = .letGo }
                onLetGo?()
            }
        } catch {
            fail(error, doing: "whether the record is open")
        }
    }

    /// Post one request and say what came of it. A refusal stops every
    /// request for her this launch, of every one of her devices, a walk
    /// already under way included: once
    /// refused, nothing more is posted, and each request is answered as
    /// refused. A not-current answer to any request owes the ask again.
    /// Never from inside a lane entry: the lane holds the session
    /// for one call, not across a wait on the server.
    private func send(_ kind: PrimerRequest.Kind, _ body: Data) async -> PrimerReply {
        assert(!PrimerDeviceLane.entered, "a request was made from inside a lane entry")
        if let code = refusal.code { return .refused(code) }
        let reply = await transport.post(PrimerRequest(kind: kind, experienceId: kept.experience,
                                                    planSha256: kept.plan, open: appHere(), body: body),
                                         for: kept.person)
        switch reply {
        case .refused(let code):
            refusal.refuse(code)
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
        _ body: @escaping @Sendable @MainActor (PrimerDevice) async -> Value,
        ifNot: @escaping @Sendable @MainActor (PrimerDevice) -> Void = { _ in }
    ) -> Task<Value?, Never> {
        made += 1
        let key = made
        let task = PrimerDeviceLane.$entered.withValue(false) {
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
        _ entry: @escaping @Sendable @MainActor (PrimerDevice) async throws -> Value
    ) async throws -> Value {
        try await queued(entry).value
    }

    /// Ask for `entry` in the lane now, after every entry asked for before
    /// it and before any asked for after this returns.
    private func queued<Value: Sendable>(
        _ entry: @escaping @Sendable @MainActor (PrimerDevice) async throws -> Value
    ) -> Task<Value, any Error> {
        let before = laneTail
        let next = Task { @MainActor [weak self] () async throws -> Value in
            await before?.value
            guard let self else { throw CancellationError() }
            return try await PrimerDeviceLane.$entered.withValue(true) { try await entry(self) }
        }
        laneTail = Task { _ = await next.result }
        return next
    }

    /// Ask for `entry` in the lane, under way: nothing waits for it.
    private func spawnEntry(_ entry: @escaping @Sendable @MainActor (PrimerDevice) async -> Void) {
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
        again: Bool, _ body: @escaping @Sendable (NuxMachineSession) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value {
        guard !ended else { throw CancellationError() }
        return try await lane { device in try await device.run(again: again, body) }
    }

    /// Make the call `body` inside an entry.
    private func run<Value: Sendable>(
        again: Bool, _ body: @escaping @Sendable (NuxMachineSession) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value {
        try await run(again: again) { session, _ in try body(session) }
    }

    /// Make the call `body` inside an entry, handed the lane's delivery moment
    /// `now` so calls that step the session never pass a clock older than the
    /// lane's catch-up (`step.rs` rejects `event.now < record.now`).
    private func run<Value: Sendable>(
        again: Bool, _ body: @escaping @Sendable (NuxMachineSession, Int64) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value {
        guard let value = try await run(again: again, when: { true }, body) else {
            throw CancellationError()
        }
        return value
    }

    /// Like [`run(again:_:)`], but checks `admitted` at the point of delivery:
    /// after waiting on the presenter lane, inside the edge turn before calling
    /// the session, and before direct session calls. Returns `nil` when dropped.
    private func run<Value: Sendable>(
        again: Bool,
        when admitted: @escaping @Sendable () -> Bool,
        _ body: @escaping @Sendable (NuxMachineSession, Int64) throws -> (Value, [NuxMachineRow])
    ) async throws -> Value? {
        guard !ended else { throw CancellationError() }
        if let edge {
            if let presenter, let answered = await presenter.server(when: admitted, body) {
                return try answered.get()
            }
            let now = nuxieMachineNow()
            return try await edge.server(now: now, when: admitted) { session in try body(session, now) }
        }
        guard admitted() else { return nil }
        do {
            return try direct { session in try body(session, nuxieMachineNow()) }
        } catch NuxMachineError.ended {
            renew()
            guard again else {
                logger.info("nux.device \(self.kept.experience, privacy: .public): the session had ended; the answer is dropped")
                throw NuxMachineError.ended
            }
            guard admitted() else { return nil }
            return try direct { session in try body(session, nuxieMachineNow()) }
        }
    }

    /// What [`reconcile(_:)`] tells the session: the notices of where she
    /// is that the gate lets through ([`takeNotices()`]), as she leaves
    /// (`received`); the same once an ask settles, and the record's presenter
    /// runs a delivery for the wakes it held (`released`); settling the gate
    /// and telling every waiting notice before a record opens (`lending`);
    /// the same as the session comes back, with her clock too (`handedBack`).
    /// `world` tells only the connection and whether the screen is clear.
    private enum Telling {
        case received, released, lending, handedBack, world
    }

    /// Where the copy the session holds stands with the server, for the
    /// gate ([`admit(_:)`]).
    typealias CopyStanding = PrimerCallDeliveryGate.Standing

    /// What comes for the copy the session holds, or for the presenter of
    /// the record that runs on it.
    enum Inbound: Equatable, Sendable {
        /// She left the app, or came back to it.
        case leave, `return`
        /// A wake the record asked for came due.
        case wake
        /// The server's answer about a send the copy has out, or the
        /// device's reply that it never arrived.
        case askedReply
        /// The server's answer to the ask with this ticket.
        case answer(ticket: Int)
        /// The connection, whether the screen is clear, or her clock.
        case fact
        /// The host's fault.
        case fault
        /// The server's answer to a report: what it took.
        case taken
    }

    /// What the gate does with something that comes for the copy.
    enum Admission: Equatable, Sendable {
        /// Applied now.
        case now
        /// Held, in the order it came, until the ask settles.
        case held
        /// Not applied: what it answers is asked for again, or it no
        /// longer has a copy to reach.
        case dropped
    }

    /// The copy's gate: for each thing that comes for the copy the session
    /// holds, or for the presenter of the record on it, whether it is
    /// applied now, held in order until the ask settles, or dropped. Nothing
    /// reaches the copy or the presenter but through here.
    ///
    /// - A leave goes now, at its own moment, after any wake due by it.
    /// - A return, and every notice after it, is held while the copy is
    ///   asking: nothing is caught up on a copy the server may say is not
    ///   current. Once the ask settles each is told at the moment it was
    ///   received, so the wakes due between her leave and her return judge
    ///   her away. Held too while the copy is let go, for the session once
    ///   its edge is back; never for that copy's presenter.
    /// - A wake is held while asking, and dropped once the copy is let go.
    /// - The answer about a send, and the reply that it never arrived, are
    ///   dropped while asking: the call stays out and the next walk asks
    ///   about it again.
    /// - The ask's answer is applied only if its ask is the newest; it is
    ///   handed in only while the session holds the copy it asked about.
    /// - The connection, the screen, her clock, the host's fault and what
    ///   the server took go now.
    ///
    /// The person's own input, her frames, touches, edits and swipes, is
    /// deliberately not a row: she acts on what she sees, and a copy the
    /// server then says is not current is let go as before. Holding her
    /// input would mean covering or blocking the screen while the server is
    /// asked, which is new product behavior no one has decided; a copy
    /// already runs unasked once `askWait` passes (Q2).
    func admit(_ inbound: Inbound) -> Admission {
        Self.admit(inbound, standing: standing, askTicket: askTicket)
    }

    /// The one admission rule shared by `@MainActor` callers and the
    /// delivery-point check inside the edge's turn.
    nonisolated static func admit(
        _ inbound: Inbound,
        standing: CopyStanding,
        askTicket: Int
    ) -> Admission {
        switch inbound {
        case .leave, .fact, .fault, .taken:
            return .now
        case .return:
            return standing == .settled ? .now : .held
        case .wake:
            switch standing {
            case .asking: return .held
            case .settled: return .now
            case .letGo: return .dropped
            }
        case .askedReply:
            return standing == .asking ? .dropped : .now
        case .answer(let ticket):
            return ticket == askTicket ? .now : .dropped
        }
    }

    /// Keep a notice that she left or came back, received now, unless it is
    /// the same as the last one received.
    private func receive(here: Bool) {
        guard here != lastHere else { return }
        lastHere = here
        _ = notices.receive(here: here, at: nuxieMachineNow())
    }

    /// The notices the gate lets through now, taken out, oldest first: each
    /// from the oldest on until one it holds, which holds every one after
    /// it ([`admit(_:)`]). Before the session has been told where she is,
    /// as `order.rs` has it, a notice before her first leave is dropped
    /// while the copy is asking: she left after it.
    private func takeNotices() -> [NuxMachinePresence] {
        if !hereTold, standing == .asking { notices.dropBeforeFirstLeave() }
        var taken: [NuxMachinePresence] = []
        while let next = notices.waiting.first, admit(next.here ? .return : .leave) == .now,
              let first = notices.takeFirst() {
            taken.append(first)
        }
        if !taken.isEmpty { hereTold = true }
        return taken
    }

    /// Hand `presences` to `presenter`, each kept there now with its own
    /// moment, in order. Returns the moment the last is kept at, for
    /// waiting until they are told in its lane
    /// ([`NuxMachineSheetPresenter.tellPresences(receivedAt:)`]); none
    /// when it kept none.
    private func hand(_ presences: [NuxMachinePresence],
                      to presenter: NuxMachineSheetPresenter) -> Int64? {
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
    /// presenter hears where she is, the notices the gate lets through are
    /// handed to it and told in its lane, and the host tells it the world;
    /// once an ask settles, a delivery runs there for the wakes it held. A
    /// copy let go is told nothing more through its presenter: what waits
    /// is told to the session once its edge is back. Otherwise the session
    /// is told the notices the gate lets through, each at its own moment,
    /// oldest first, then the connection and whether the screen is clear,
    /// as they are now. As it comes back, her clock too. A presenter named
    /// for the session and not yet lent it is handed the same notices
    /// ([`free(for:)`]).
    private func reconciled(_ telling: Telling) async {
        guard !ended else { return }
        if telling == .lending { settleGateForStart() }
        if edge != nil, let presenter, presenter.hearsPresence {
            guard standing != .letGo else { return }
            let presences = telling == .world ? [] : takeNotices()
            let last = hand(presences, to: presenter) ?? (telling == .released ? nuxieMachineNow() : nil)
            if let last { await presenter.tellPresences(receivedAt: last) }
            return
        }
        let presences = telling == .world ? [] : takeNotices()
        let world = worldNow()
        let clock = telling == .handedBack
        let now = nuxieMachineNow()
        do {
            _ = try await run(again: true) { session in
                var rows: [NuxMachineRow] = []
                // Where she is first: each notice was received before now.
                for presence in presences { rows += try session.presence(here: presence.here, now: presence.at) }
                if clock { rows += try session.clock(PrimerClock(), now: now) }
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
            try direct { session in ((), try session.clock(PrimerClock(), now: now)) }
        } catch NuxMachineError.ended {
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
            let reopened = try Self.opened(
                kept: kept,
                openSession: openSession,
                disk: disk,
                expectedInstallId: deviceSync != nil ? boundDeviceInstallId : nil,
                world: worldNow(),
                logger: logger
            )
            session = reopened.session
            sessionId = reopened.sessionId
            fence.updateSessionId(reopened.sessionId)
            resetCallAttempts()
            // Machine-held server answers are memory-only and are not restored
            // from disk; clear prior live-answer admission for the replacement
            // session while preserving the answer sequence floor so an older
            // answer republished by `applyFacts` cannot restore admission.
            invalidateLiveAnswer(requireNewerAnswerSequence: true)
            owesAsk = true
            let now = nuxieMachineNow()
            try direct { session in ((), try session.presence(here: here, now: now)) }
            hereTold = true
            if deviceSync != nil {
                let claimed = claimAsk()
                walk { device in
                    guard await device.ask(claimed, fromProfile: false, reuseBootstrapAnswer: false) else { return }
                    await device.serverPart()
                }
            }
            logger.info("nux.device \(self.kept.experience, privacy: .public): a fault ended the session; made again")
        } catch {
            fail(error, doing: "making the session again")
        }
    }

    /// Call the session here, while no edge holds it, and write the disk.
    /// Rows it leaves have no record to go to, and are logged.
    private func direct<Value>(_ body: (NuxMachineSession) throws -> (Value, [NuxMachineRow])) throws -> Value {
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

/// Lock-protected delivery gate shared between `@MainActor` `PrimerDevice` and
/// synchronous delivery-point checks inside `NuxMachineSheetPresenter` and
/// `NuxMachineEdge` turns:
/// - `standing`: where the copy stands with the server (`Standing`).
/// - `recordEpoch`: monotonic epoch incremented atomically with clearing
///   `PrimerServerCallAttempts` on record close, renewal, or device end so stale
///   tasks from an older epoch can never post, deliver, or leak entries.
/// - `attempts`: per-call attempt state, revalidated at delivery time so a
///   queued offline reply can never settle a call after a newer server attempt
///   has started or succeeded.
package final class PrimerCallDeliveryGate: @unchecked Sendable {
    package enum Standing: Equatable, Sendable {
        /// An ask whether it is current is under way and has not settled.
        case asking
        /// The last ask settled: answered, failed, not asked, or not
        /// answered within `askWait`.
        case settled
        /// The server heard its ending, or said it is not current: the
        /// record on it ends, and its edge goes back.
        case letGo
    }

    private let lock = NSLock()
    private var _standing: Standing = .asking
    private var _recordEpoch: UInt64 = 0
    private var _attempts = PrimerServerCallAttempts()

    package init() {}

    package var standing: Standing {
        get { lock.withLock { _standing } }
        set { lock.withLock { _standing = newValue } }
    }

    package var recordEpoch: UInt64 {
        lock.withLock { _recordEpoch }
    }

    package func isCurrent(epoch: UInt64) -> Bool {
        lock.withLock { _recordEpoch == epoch }
    }

    package var trackedAttemptsCount: Int {
        lock.withLock { _attempts.count }
    }

    @discardableResult
    package func resetForNewEpoch() -> UInt64 {
        lock.withLock {
            _recordEpoch &+= 1
            _attempts.removeAll()
            return _recordEpoch
        }
    }

    package func canDeliverAsked(epoch: UInt64) -> Bool {
        lock.withLock {
            _recordEpoch == epoch
                && PrimerDevice.admit(.askedReply, standing: _standing, askTicket: 0) == .now
        }
    }

    package func canDeliverOffline(call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            _recordEpoch == epoch
                && PrimerDevice.admit(.askedReply, standing: _standing, askTicket: 0) == .now
                && _attempts.notPosted(for: call) == .offline
        }
    }

    /// Atomically verify epoch, admission, and offline eligibility right before
    /// `session.reply(call, .failure(.offline))` and mark `call` settled under
    /// the same lock so no concurrent `promoteReservation` can start a server
    /// post between `session.reply` and `MainActor` resumption.
    package func claimOfflineDelivery(for call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            guard _recordEpoch == epoch,
                  PrimerDevice.admit(.askedReply, standing: _standing, askTicket: 0) == .now,
                  _attempts.notPosted(for: call) == .offline
            else { return false }
            _attempts.settled(call)
            return true
        }
    }

    package func isSettled(_ call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            _recordEpoch != epoch || _attempts.isSettled(call)
        }
    }

    package func nextRequestKind(for call: NuxMachineCallID) -> PrimerRequest.Kind {
        lock.withLock { _attempts.nextRequestKind(for: call) }
    }

    package func notPosted(for call: NuxMachineCallID, epoch: UInt64) -> NuxMachineServerCallOutcome {
        lock.withLock {
            guard _recordEpoch == epoch else { return .keepOut }
            return _attempts.notPosted(for: call)
        }
    }

    @discardableResult
    package func reserveAttempt(for call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            guard _recordEpoch == epoch, !_attempts.isSettled(call) else { return false }
            _attempts.reserveAttempt(for: call)
            return true
        }
    }

    package func promoteReservation(for call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            guard _recordEpoch == epoch else { return false }
            return _attempts.promoteReservation(for: call)
        }
    }

    package func cancelReservation(for call: NuxMachineCallID, epoch: UInt64) {
        lock.withLock {
            guard _recordEpoch == epoch else { return }
            _attempts.cancelReservation(for: call)
        }
    }

    @discardableResult
    package func beginAttempt(for call: NuxMachineCallID, epoch: UInt64) -> Bool {
        lock.withLock {
            guard _recordEpoch == epoch, !_attempts.isSettled(call) else { return false }
            _attempts.beginAttempt(for: call)
            return true
        }
    }

    package func abandonAttempt(for call: NuxMachineCallID, epoch: UInt64) {
        lock.withLock {
            guard _recordEpoch == epoch else { return }
            _attempts.abandonAttempt(for: call)
        }
    }

    @discardableResult
    package func cancelUnstartedAttempt(for call: NuxMachineCallID, epoch: UInt64) -> NuxMachineServerCallOutcome {
        lock.withLock {
            guard _recordEpoch == epoch else { return .handled }
            return _attempts.cancelUnstartedAttempt(for: call)
        }
    }

    package func finishAttempt(
        for call: NuxMachineCallID,
        outcome: NuxMachineServerCallOutcome,
        wasArrival: Bool,
        epoch: UInt64
    ) -> NuxMachineServerCallOutcome {
        lock.withLock {
            guard _recordEpoch == epoch else { return .handled }
            return _attempts.finishAttempt(for: call, outcome: outcome, wasArrival: wasArrival)
        }
    }

    package func settled(_ call: NuxMachineCallID, epoch: UInt64) {
        lock.withLock {
            guard _recordEpoch == epoch else { return }
            _attempts.settled(call)
        }
    }

    package func reopen(_ call: NuxMachineCallID, epoch: UInt64) {
        lock.withLock {
            guard _recordEpoch == epoch else { return }
            _attempts.reopen(call)
        }
    }
}

/// Whether the task running now is inside an entry of a device's lane: a
/// request made there asserts, since an entry holds the session for one
/// call and never across a wait on the server.
enum PrimerDeviceLane {
    @TaskLocal static var entered = false
}

/// Whether the server refused a person on this phone, and the code it
/// said: one for each person in the host, shared by the devices of all her
/// Experiences and kept as a device is made again, so once the server
/// refuses her nothing more is sent for her this launch.
@MainActor
final class PrimerRefusal {
    private(set) var code: String?

    /// The server refused her with `code`: the first refusal is kept.
    func refuse(_ code: String) {
        if self.code == nil { self.code = code }
    }
}

/// Shared per-call arrival-attempt state for server-placed sends on the open
/// copy, used by both the edge's initial post (`postCallArrival`) and every
/// walk (`askAboutCallsNow`) so one place decides whether a call may settle
/// offline or must stay out.
///
/// States follow `NuxMachineServerCallOutcome` (`.answer`, `.keepOut`,
/// `.offline`):
/// - `unproven`: no attempt has returned `.answer`, returned `.keepOut`, or
///   been abandoned while in flight. An `.offline` outcome (or never-posted
///   check) may settle the call offline only here with `inFlight == 0`.
/// - `keepOut`: at least one attempt may have reached the server (`.keepOut` or
///   abandoned in flight), and no `call_arrival` has returned `.answer` yet.
///   Later `.offline` replies must not settle offline; the next walk reposts
///   `call_arrival` (`Arrived::Again`).
/// - `answered`: at least one `call_arrival` returned `.answer` (arrival taken).
///   Later `.offline` replies must not settle offline; the next walk posts
///   `ask_about_call` (`Outcomes::asked`).
/// - `settled`: the call settled on the session while other attempts were still
///   in flight; late replies return `.handled` (never redelivering or settling
///   offline, and never aborting a walk over other calls), and the tombstone is
///   pruned once `inFlight` returns to zero.
package struct PrimerServerCallAttempts: Equatable, Sendable {
    package enum State: Equatable, Sendable {
        case unproven
        case keepOut
        case answered
        case settled
    }

    package struct Entry: Equatable, Sendable {
        package var state: State = .unproven
        package var inFlight = 0
        package var preparing = 0
        package var sawOfflineRefusal = false

        package init(
            state: State = .unproven,
            inFlight: Int = 0,
            preparing: Int = 0,
            sawOfflineRefusal: Bool = false
        ) {
            self.state = state
            self.inFlight = inFlight
            self.preparing = preparing
            self.sawOfflineRefusal = sawOfflineRefusal
        }

        var hasHolders: Bool { inFlight > 0 || preparing > 0 }
    }

    private var entries: [NuxMachineCallID: Entry] = [:]

    package init() {}

    /// Number of tracked entries currently retained (for tests).
    package var count: Int { entries.count }

    package func entry(for call: NuxMachineCallID) -> Entry {
        entries[call] ?? Entry()
    }

    /// The request kind the next walk should post for `call`: `ask_about_call`
    /// only after `call_arrival` returned `.answer`; otherwise `call_arrival`.
    package func nextRequestKind(for call: NuxMachineCallID) -> PrimerRequest.Kind {
        entry(for: call).state == .answered ? .askAboutCall : .callArrival
    }

    package func isSettled(_ call: NuxMachineCallID) -> Bool {
        entry(for: call).state == .settled
    }

    /// Outcome when `call` was never posted (offline or refused before sending).
    package func notPosted(for call: NuxMachineCallID) -> NuxMachineServerCallOutcome {
        let current = entry(for: call)
        guard current.state == .unproven, current.inFlight == 0 else { return .keepOut }
        return .offline
    }

    /// Reserve a pending attempt before an `await` (such as reading
    /// `session.callArrival(for:)`), so a concurrent `settled(call)` retains a
    /// `.settled` tombstone across the suspension without treating the
    /// un-posted reservation as an in-flight network request.
    package mutating func reserveAttempt(for call: NuxMachineCallID) {
        var current = entry(for: call)
        current.preparing += 1
        entries[call] = current
    }

    /// Promote a reservation to an in-flight attempt right before sending.
    /// Returns `false` (and prunes the tombstone if no holders remain) when
    /// `call` settled during the reservation, so the caller skips posting.
    package mutating func promoteReservation(for call: NuxMachineCallID) -> Bool {
        var current = entry(for: call)
        current.preparing = max(0, current.preparing - 1)
        if current.state == .settled {
            storeOrPrune(current, for: call)
            return false
        }
        current.inFlight += 1
        entries[call] = current
        return true
    }

    /// Release a reservation that will not be sent (no arrival bytes, error, or
    /// shutdown), without promoting `.unproven` to `.keepOut`.
    package mutating func cancelReservation(for call: NuxMachineCallID) {
        guard var current = entries[call] else { return }
        current.preparing = max(0, current.preparing - 1)
        storeOrPrune(current, for: call)
    }

    package mutating func beginAttempt(for call: NuxMachineCallID) {
        var current = entry(for: call)
        current.inFlight += 1
        entries[call] = current
    }

    /// Release an in-flight slot that was skipped before `device.send` ran
    /// (cancelled or stale epoch): decrements `inFlight` and prunes without
    /// promoting `.unproven` to `.keepOut`. Returns `.offline` if another
    /// attempt already proved an offline refusal while this unstarted attempt
    /// was the last remaining in-flight slot, or `.handled` if already settled.
    @discardableResult
    package mutating func cancelUnstartedAttempt(for call: NuxMachineCallID) -> NuxMachineServerCallOutcome {
        guard var current = entries[call] else { return .keepOut }
        current.inFlight = max(0, current.inFlight - 1)
        if current.state == .settled {
            storeOrPrune(current, for: call)
            return .handled
        }
        if current.state == .unproven, current.inFlight == 0, current.sawOfflineRefusal {
            current.sawOfflineRefusal = false
            storeOrPrune(current, for: call)
            return .offline
        }
        storeOrPrune(current, for: call)
        return .keepOut
    }

    /// An in-flight attempt ended without a reply (cancelled or device ended):
    /// if the call already settled, prune the tombstone once no holders remain;
    /// otherwise move `.unproven` to `.keepOut` because the post may have
    /// reached the server.
    package mutating func abandonAttempt(for call: NuxMachineCallID) {
        guard var current = entries[call] else { return }
        current.inFlight = max(0, current.inFlight - 1)
        if current.state == .settled {
            storeOrPrune(current, for: call)
            return
        }
        if current.state == .unproven { current.state = .keepOut }
        current.sawOfflineRefusal = false
        entries[call] = current
    }

    /// Decide the outcome of a finished attempt against the call's shared state.
    /// Every outcome for an already-settled call returns `.handled` (never
    /// redelivering or settling offline, and allowing a walk to continue to
    /// subsequent calls) and prunes the tombstone once no holders remain.
    package mutating func finishAttempt(
        for call: NuxMachineCallID,
        outcome: NuxMachineServerCallOutcome,
        wasArrival: Bool
    ) -> NuxMachineServerCallOutcome {
        var current = entry(for: call)
        current.inFlight = max(0, current.inFlight - 1)
        if current.state == .settled {
            storeOrPrune(current, for: call)
            return .handled
        }
        switch outcome {
        case .answer(let bytes):
            if wasArrival { current.state = .answered }
            current.sawOfflineRefusal = false
            storeOrPrune(current, for: call)
            return .answer(bytes)
        case .keepOut, .handled:
            if current.state == .unproven { current.state = .keepOut }
            current.sawOfflineRefusal = false
            entries[call] = current
            return .keepOut
        case .offline:
            if current.state == .unproven, current.inFlight == 0 {
                current.sawOfflineRefusal = false
                storeOrPrune(current, for: call)
                return .offline
            }
            if current.state == .unproven {
                current.sawOfflineRefusal = true
            }
            entries[call] = current
            return .keepOut
        }
    }

    /// Mark `call` settled: keep a `.settled` tombstone only while other
    /// attempts are in flight or being prepared; prune immediately otherwise.
    package mutating func settled(_ call: NuxMachineCallID) {
        guard var current = entries[call] else { return }
        if !current.hasHolders {
            entries.removeValue(forKey: call)
        } else {
            current.state = .settled
            current.sawOfflineRefusal = false
            entries[call] = current
        }
    }

    /// Clear `.answered` when an `Asked::Offline` follow-up reply was dropped
    /// by admission, so the next walk after the ask settles reposts `call_arrival`.
    package mutating func reopen(_ call: NuxMachineCallID) {
        guard var current = entries[call] else { return }
        if current.state == .answered {
            current.state = .unproven
            storeOrPrune(current, for: call)
        }
    }

    package mutating func removeAll() {
        entries.removeAll()
    }

    private mutating func storeOrPrune(_ current: Entry, for call: NuxMachineCallID) {
        if !current.hasHolders, current.state == .unproven || current.state == .settled {
            entries.removeValue(forKey: call)
        } else {
            entries[call] = current
        }
    }
}

/// Whether a device may still write its disk, whether what the disk is kept
/// for has been said beside it, and the bytes it last tried to write. The
/// host closes it as the device goes, before it keeps or prunes the disks: a
/// write in flight finishes first, and none comes after.
final class PrimerDiskFence: @unchecked Sendable {
    private let lock = NSLock()
    private var sessionId: String?
    private var installId: UUID?
    private var open = true
    private var described = false
    private var last: Data?
    /// The disk holds `last`.
    private var held = false

    init(sessionId: String? = nil, installId: UUID? = nil) {
        self.sessionId = sessionId
        self.installId = installId
    }

    var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open && held
    }

    func updateSessionId(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        if sessionId != id {
            sessionId = id
            described = false
        }
    }

    func updateInstallId(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if installId != id {
            installId = id
            described = false
        }
    }

    /// Write `bytes` as `kept` names, unless the fence is closed or they are
    /// the bytes last tried; the first time, what the disk is kept for is
    /// said beside it, and no write comes until that holds. `changed` when
    /// they were new, whether or not the write held: the session's state
    /// changed either way, and a write that failed is not tried again for
    /// the same bytes, so the step is counted once. `held` while the disk
    /// holds them.
    func write(_ bytes: Data, to disk: PrimerDisk, as kept: PrimerDisk.Kept) -> (changed: Bool, held: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return (false, false) }
        let isNew = (bytes != last)
        // Skip only when the exact bytes are already durably held on disk; if a previous
        // write of these bytes failed (`held == false`), retry once storage recovers.
        guard isNew || !held else { return (false, true) }
        last = bytes
        held = false
        do {
            if !described {
                // If an older file exists for a different install or session, remove it
                // before writing `.about` so a crash or failed write between `.about` and
                // session bytes can never label old bytes as belonging to the new install.
                if disk.read(kept) != nil {
                    let existing = disk.readAbout(kept)
                    if existing?.installId != installId || existing?.sessionId != sessionId {
                        try disk.remove(kept)
                    }
                }
                try disk.describe(kept, sessionId: sessionId, installId: installId)
                described = true
            }
            try disk.write(bytes, as: kept)
            held = true
        } catch {
            Logger(subsystem: "io.nuxie.sdk", category: "PrimerDevice").error("""
                nux.disk \(kept.experience, privacy: .public) not written: \(String(describing: error), privacy: .public)
                """)
        }
        return (isNew, held)
    }

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }
}
extension NuxMachineSaidKind {
    /// Maps a machine said kind to `POST /v1/sync`'s `SyncPrimerSaidKind`.
    package var deviceSyncKind: SyncPrimerSaidKind {
        switch self {
        case .word: return .word
        case .told: return .told
        case .start: return .start
        case .opened: return .opened
        case .saved: return .saved
        case .note: return .note
        case .send: return .send
        case .ending: return .ending
        }
    }
}

extension NuxMachineServerCallOutcome {
    package init(_ reply: PrimerReply) {
        switch reply {
        case .answer(let bytes):
            self = .answer(bytes)
        case .later:
            self = .keepOut
        case .notCurrent, .faulted, .refused:
            self = .offline
        }
    }
}
#endif
