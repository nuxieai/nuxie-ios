#if os(iOS) && !targetEnvironment(macCatalyst)
import Foundation
import Network
import Nuxie
import os
import UIKit

/// The one owner of the Nux Experiences on this device: it runs each
/// Experience an admitted profile lists, from that publication's plan and
/// views, as `Nuxie` hands them in ([`NuxExperienceRunner`]).
///
/// - **Files.** As a profile lists a publication, its plan and views are
///   fetched first, then each picture and font in the background
///   ([`NuxFiles`]). Once the plan and views are on the device the
///   Experience is open: a session reads which events its client starts on
///   (`nux_machine_start_event`). The files and disks of publications no
///   longer listed go once a profile says so: not before a profile has
///   been heard since the host began, and not while the same person's
///   profile is away.
/// - **Records.** Each committed event of the person on the device, whose
///   profile is listed, queues a record for her of every open Experience
///   whose client starts on it, in the profile's order, with the event's
///   values by name. An
///   event that happened before the Experience opened queues nothing. An
///   Experience has one record at a time, a record of an earlier
///   publication of it still running included. Records start one at a
///   time, in the order queued. Each start opens a session from the plan
///   and views, hands it what the device kept on disk for that person
///   ([`NuxDisk`]), tells
///   it the person's clock, the connection and whether the screen is
///   clear, as they are when the start runs, and starts it in a presenter
///   of its own. After every call that delivers something the session's
///   disk is written again, until the record ends or is let go.
/// - **Tracks.** A `track` a record's client made is an event in the SDK's
///   own queue ([`NuxTracks`], [`NuxTrackService`]), captured with an id
///   its parts give ([`NuxTrackID`]) and the moment it was made. The host
///   reads the tracks a session lists only from a disk that holds them:
///   after each delivery whose disk was written, and from the disk kept
///   for the listed person as each Experience opens, and from each of her
///   disks a prune is about to remove, by the plan and views said beside
///   it; such a disk stays until each of its tracks is captured. A disk is
///   written only once that is said. A kill before the disk write loses the track from the disk and the
///   queue alike; a kill after it loses nothing, as the next launch reads
///   the disk, whether its publication is still listed or not, and captures
///   the same track under the same id. The capture runs after the delivery,
///   outside the record's turn, and is routed as `Nuxie.track` is: it comes back as an offered
///   event ([`offer(_:)`]) like any other, so a record whose Experience
///   starts on that event, once over, starts again.
/// - **Over.** A record or a listing leaves the host only once everything
///   it started is done, so nothing it started outlives it. A record is
///   over once its start has returned, its page is down and no file its
///   page asked for is still being fetched, and it has ended: its session
///   ended, it was ended at once, or, still queued, its publication is no
///   longer listed. Ended at once (someone else is here, the profiles are
///   cleared, the host ends), a record is closing: its session and disk
///   are let go then and there, and until it is over it hears nothing, is
///   never given the screen and keeps the screen only while its page is
///   still up. A listing the profile no longer lists is closing too: its
///   fetches are stopped, and it is over once each has ended. Each keeps
///   naming its files until it is over, and the files are kept again as
///   it goes.
/// - **Whose it is.** Identity tells the host who is on the device as it
///   changes, before anything else hears of it ([`personIs(_:)`]). Every
///   record, every disk, the listing and every event carry the key of the
///   person they belong to, read once, where that work began. When someone
///   else is here, every record of anyone else ends at once, as after a
///   kill: its session is let go with no ending reported, its disk goes,
///   and its page goes. Her listing goes with it, its fetches stopped, as if her
///   profile were withdrawn. A disk kept for anyone else is never read and
///   goes, at launch too. A profile or an event of anyone else starts
///   nothing. Stored files are named by the hash of their bytes and are
///   nobody's: they stay while a listing names them. `personIs` is the one
///   owner of a change of person: the withdrawal the change makes later
///   only moves the admission on.
/// - **When the profile goes.** When the profiles are cleared, every record
///   ends at once. When the same person's profile
///   goes (her locale changed, she signed in, or her cached profile was
///   refused), or a profile lists a new publication of an Experience, a
///   record already started runs on until it is over.
/// - **One page at a time.** The screen goes to the first record, in the
///   profile's order, that wants to show a page, and stays with it while it
///   wants one or shows one. Every other record is told the screen is not
///   clear while another's page shows, and opens no page of its own:
///   nothing is queued, and what it shows when the screen comes back is
///   what its record shows then. A closing record's page holds the screen
///   until it is down.
/// - **The world.** The connection comes from the network path; the clock is
///   handed in again when the phone's time zone changes. Each presenter
///   says itself whether the person is in the app.
///
/// Every record changes state in one place, [`settle()`], run after every
/// change: a profile listed or withdrawn, an event offered, a record's
/// report, a page wanted, shown or down, a fetch ended, the end.
///
/// A page opens once every picture and font the publication's views draw
/// is on the device; until then it shows the loading screen, and the
/// recovery screen if a file fails. That is a step on the way to drawing a
/// page before its files are in.
@MainActor
package final class NuxHost: NuxExperienceRunner {
    /// One listed publication: its files and, once its plan and views are
    /// on the device, the moment it opened and the events its client starts
    /// on. Once the profile no longer lists it, it is closing: its fetches
    /// are stopped, and it is kept, naming its files and starting nothing,
    /// until every fetch it started has ended.
    @MainActor
    private final class Listed {
        let publication: NuxPublication
        let base: URL
        var opened: (plan: Data, views: Data, at: Date, starts: Set<String>)?
        var fetching: [Task<Void, Never>] = []
        /// The fetches it started that have not ended.
        var running = 0
        /// The profile no longer lists it.
        var closing = false
        let ending = NuxEnding()
        /// Its plan and views could not be fetched; they are fetched again
        /// when the connection comes back or a profile lists it again.
        var unfetched = false

        init(publication: NuxPublication, base: URL) {
            self.publication = publication
            self.base = base
        }

        var id: String { publication.experienceId }
    }

    /// One record of an Experience, from the event that queues it until it
    /// is over. It holds only what its session does not know: that it waits
    /// its turn or is starting, its presenter, and its start while in
    /// flight. Whether it runs or has ended, and whether it wants or shows a
    /// page, its presenter says from the session's reports. It is leaving
    /// while its publication is no longer listed. Ended at once, it is
    /// closing: its session and disk are let go, and it is kept, hearing no
    /// event and never given the screen, until everything it started is
    /// done.
    @MainActor
    private final class NuxRecord {
        enum Phase {
            /// Waiting its turn to start, on the event `event` with its
            /// `values`.
            case queued(event: String, values: [NuxieMachineNamedValue])
            /// Its presenter is starting it.
            case starting
            /// Its session has answered the start: the record runs, or is
            /// over.
            case started
        }

        let experience: Listed
        /// The person it runs for: what it keeps on disk is hers.
        let person: UInt64
        var phase: Phase
        var presenter: NuxieMachineSheetPresenter?
        /// Whether its session may still write its disk.
        let disk = NuxDiskFence()
        var start: Task<Void, Never>?
        /// Its presenter's start has returned: heard by the next settle.
        var startReturned = false
        /// It was ended at once: a person change, a clear or the host's end.
        var closing = false
        /// Files its page asked for whose asks are not over.
        var downloads = 0
        let ending = NuxEnding()

        init(experience: Listed, person: UInt64, phase: Phase) {
            self.experience = experience
            self.person = person
            self.phase = phase
        }

        var id: String { experience.id }

        /// The file its disk is kept in.
        var kept: NuxDisk.Kept {
            NuxDisk.Kept(person: person, experience: id, plan: experience.publication.plan.sha256)
        }
    }

    /// An event offered and not yet settled, and the person it was
    /// committed for.
    private struct Offer {
        let name: String
        let at: Date
        let values: [NuxieMachineNamedValue]
        let person: UInt64
    }

    /// What the profile channel last handed in.
    private enum Wanted {
        /// Nothing since the host began: every file stored stays until a
        /// profile says which to keep.
        case unheard
        /// The same person's profile went (her locale changed, she signed
        /// in, or her cached profile was refused): nothing is listed, and
        /// what is stored stays for her next profile to say. Someone else
        /// arriving withdraws it.
        case held
        /// The profile went with the person: nothing is listed.
        case withdrawn
        /// The profile of `person` lists `publications`, their files under
        /// `base`. Someone else arriving withdraws it.
        case listed(publications: [NuxPublication], base: URL, person: UInt64)
    }

    private let presentingFrom: @MainActor () -> UIViewController?
    private var services: NuxExperienceServices?
    private var wanted = Wanted.unheard
    /// Who is on the device, as identity last said, or as the first
    /// profile says until identity has.
    private var here: UInt64?
    /// The latest admission the profile channel handed in.
    private var admission: UInt64 = 0
    /// The listed publications, in the profile's order.
    private var listed: [Listed] = []
    /// The records, in the order queued.
    private var records: [NuxRecord] = []
    private var offers: [Offer] = []
    /// Every record ends at the next settle: the person changed, the
    /// profiles were cleared, or the host ends.
    private var endingAll = false
    /// The record that has the screen.
    private var onScreen: ObjectIdentifier?
    /// The stored files the host names now, which a prune reads as it runs.
    private let kept = NuxKeptFiles()
    /// The latest prune of the stored files. Each waits for the one before,
    /// and the end waits for the last.
    private var pruning: Task<Void, Never>?
    private var settling = false
    private var settleAgain = false
    private var monitor: NWPathMonitor?
    private var online: Bool?
    private var timeZoneObserver: NSObjectProtocol?
    /// Where the records' tracks go while the host is begun.
    private var tracks: NuxTracks?
    private let logger = Logger(subsystem: "io.nuxie.sdk", category: "NuxHost")

    /// A host whose pages are presented from what `presentingFrom` gives
    /// when a record starts: by default, the top view controller of the
    /// app's key window.
    package init(presentingFrom: @escaping @MainActor () -> UIViewController? = { NuxHost.topViewController() }) {
        self.presentingFrom = presentingFrom
    }

    // MARK: NuxExperienceRunner

    package func begin(_ services: NuxExperienceServices) async {
        guard self.services == nil else { return }
        self.services = services
        tracks = NuxTracks(service: services.tracks, install: services.install)
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tellEach(.clock(NuxClock(timeZone: .current))) }
        }
        list()
        settle()
    }

    package func personIs(_ person: UInt64) {
        guard here != person else { return }
        here = person
        // Her profile goes now, as its withdrawal would: nothing of hers is
        // listed or fetched. The withdrawal itself comes later.
        switch wanted {
        case .unheard, .withdrawn: break
        case .listed(_, _, let listedFor) where listedFor == person: break
        case .held, .listed: wanted = .withdrawn
        }
        // Listing prunes what is stored: her disks go, and those of her
        // records go as the settle ends them.
        list()
        settle()
    }

    package func profile(_ publications: [NuxPublication], assetBase: URL, person: UInt64,
                         admission: UInt64) async {
        if here == nil { here = person }
        // A profile handed in before identity moved on to someone else.
        guard person == here, heard(admission) else { return }
        wanted = .listed(publications: publications, base: assetBase, person: person)
        list()
        settle()
    }

    package func withdraw(admission: UInt64, reason: NuxWithdrawal) async {
        guard heard(admission) else { return }
        switch reason {
        case .personChanged:
            // `personIs` let go of her as identity changed, before this
            // withdrawal was made: it only moves the admission on. A
            // profile of whoever is here now, admitted since, stays listed.
            return
        case .cleared:
            // Nothing of hers runs on for the person who arrives, and
            // nothing she kept stays.
            wanted = .withdrawn
            endingAll = true
        case .locale, .signedIn, .refused:
            // The same person: her records run on until they are over, and
            // what she kept stays.
            wanted = .held
        }
        list()
        settle()
    }

    package func offer(_ event: NuxEvent) async {
        guard services != nil else { return }
        let values = event.values.sorted { $0.key < $1.key }.map { name, value in
            NuxieMachineNamedValue(name: name, value: NuxieMachineValue(value))
        }
        offers.append(Offer(name: event.name, at: event.at, values: values, person: event.person))
        settle()
    }

    package func end() async {
        guard let files = services?.files else { return }
        // Every record ends at once and every listing goes: each is kept,
        // closing, until everything it started is done.
        endingAll = true
        settle()
        for listing in openListings {
            listing.closing = true
            listing.fetching.forEach { $0.cancel() }
        }
        wanted = .unheard
        here = nil
        admission = 0
        offers = []
        monitor?.cancel()
        monitor = nil
        online = nil
        if let timeZoneObserver { NotificationCenter.default.removeObserver(timeZoneObserver) }
        timeZoneObserver = nil
        services = nil
        // Each presenter has ended, so a start still in flight stops short
        // of its record; the files stop every fetch under way, a session's
        // included. Once every closing record and listing is over, nothing
        // of this setup runs.
        await files.close()
        settle()
        for record in records { await record.ending.wait() }
        for listing in listed { await listing.ending.wait() }
        // Every capture handed is made or has failed: nothing calls the
        // track service after the end.
        await tracks?.drain()
        tracks = nil
        // None of them keeps the files again once the services are gone,
        // so this prune is the last.
        await pruning?.value
        pruning = nil
    }

    /// Whether a call of `admission` is the latest admission's: one numbered
    /// below the latest heard is from an admission since superseded.
    private func heard(_ admission: UInt64) -> Bool {
        guard admission >= self.admission else { return false }
        self.admission = admission
        return true
    }

    // MARK: Records

    /// Settle every record against what changed. The one place a record
    /// changes state. A change it makes that calls back here (a presenter
    /// told it may open a page, say) settles again once this one is done.
    private func settle() {
        guard !settling else {
            settleAgain = true
            return
        }
        settling = true
        repeat {
            settleAgain = false
            settleOnce()
        } while settleAgain
        settling = false
    }

    private func settleOnce() {
        // over: a record or listing leaves once everything it started is
        // done, so nothing it started outlives it. This runs after the end
        // too, while what the end closed finishes.
        let over = records.filter(isOver)
        let gone = listed.filter { $0.closing && $0.running == 0 }
        if !over.isEmpty || !gone.isEmpty {
            over.forEach { $0.disk.close() }
            records.removeAll { record in over.contains { $0 === record } }
            listed.removeAll { listing in gone.contains { $0 === listing } }
            over.forEach { $0.ending.finish() }
            gone.forEach { $0.ending.finish() }
            // What a closing record or listing named, and a record of a
            // publication no longer listed, goes.
            if let services, !gone.isEmpty || over.contains(where: { record in
                record.closing || !openListings.contains { $0 === record.experience }
            }) {
                keepStored(services)
            }
        }
        guard let services else { return }
        // Every record ends at once.
        if endingAll {
            endingAll = false
            for record in records where !record.closing { close(record) }
            keepStored(services)
            settleAgain = true
        }
        // A record of anyone but the person on the device ends at once, as
        // after a kill, and her disk goes with the prune.
        if let here {
            let departing = records.filter { !$0.closing && $0.person != here }
            if !departing.isEmpty {
                for record in departing { close(record) }
                keepStored(services)
                settleAgain = true
            }
        }
        // queued: each offered event committed for the person whose
        // profile is listed, while she is the person on the device, queues
        // a record for her of every open Experience whose client starts on
        // it, in the profile's order, unless that Experience has a record
        // already. An event of anyone else queues nothing.
        if case .listed(_, _, let person) = wanted, person == here {
            for offer in offers where offer.person == person {
                for experience in openListings {
                    guard let opened = experience.opened, offer.at >= opened.at,
                          opened.starts.contains(offer.name),
                          !records.contains(where: { !$0.closing && $0.id == experience.id }) else { continue }
                    records.append(NuxRecord(experience: experience, person: person,
                                             phase: .queued(event: offer.name, values: offer.values)))
                }
            }
        }
        offers = []
        // starting to started: its session answered the start, or the
        // start returned without one.
        for record in records where !record.closing {
            guard case .starting = record.phase, let presenter = record.presenter else { continue }
            if case .notStarted = presenter.status.record, !record.startReturned { continue }
            record.phase = .started
        }
        // queued to starting: one at a time, in the order queued.
        let open = records.filter { !$0.closing }
        if !open.contains(where: { if case .starting = $0.phase { true } else { false } }),
           let next = open.first(where: { if case .queued = $0.phase { true } else { false } }) {
            if !start(next, services: services) {
                close(next)
                settleAgain = true
            }
        }
        giveTheScreen()
        watchConnection()
    }

    /// End `record` at once, as after a kill: its session is let go with
    /// nothing reported, its disk with it, and its page goes. It is kept,
    /// closing, until everything it started is done.
    private func close(_ record: NuxRecord) {
        record.closing = true
        record.disk.close()
        record.presenter?.end()
    }

    /// Whether `record` is over: everything it started is done (its start
    /// has returned, its page is down, and no file its page asked for is
    /// still being fetched), and it has ended: it was ended at once, its
    /// session has ended, or, still queued, its publication is no longer
    /// listed.
    private func isOver(_ record: NuxRecord) -> Bool {
        let done = (record.start == nil || record.startReturned) && record.downloads == 0
            && record.presenter?.screenClaim.showing != true
        guard done else { return false }
        if record.closing { return true }
        switch record.phase {
        case .queued:
            return !openListings.contains { $0 === record.experience }
        case .starting:
            return false
        case .started:
            guard let presenter = record.presenter else { return true }
            let status = presenter.status.record
            if case .notStarted = status { return true }
            return status.isFinal
        }
    }

    /// The listings the profile lists now, in its order.
    private var openListings: [Listed] {
        listed.filter { !$0.closing }
    }

    /// Start `record` in a presenter of its own, presenting from what is on
    /// top now and kept from opening a page until it has the screen. Its
    /// session is opened when the start runs, and told the world as it is
    /// then. False when there is no window to present from.
    private func start(_ record: NuxRecord, services: NuxExperienceServices) -> Bool {
        guard case .queued(let event, let values) = record.phase, let opened = record.experience.opened else {
            return false
        }
        guard let host = presentingFrom() else {
            logger.error("nux.start \(record.id, privacy: .public) on \(event, privacy: .public): no window")
            return false
        }
        let presenter = NuxieMachineSheetPresenter(host: host) { [weak self] _ in self?.settle() }
        presenter.onScreenClaim = { [weak self] _ in self?.settle() }
        presenter.blocked = true
        record.presenter = presenter
        record.phase = .starting
        let disk = disk(services)
        let id = record.id
        let place = record.kept
        let store = NuxStore(service: services.store, person: record.person,
                             publication: record.experience.publication)
        // The record owns each file its page asks for until that ask is
        // over: it is not over before then.
        let bytes = NuxByteSource(publication: record.experience.publication, base: record.experience.base,
                                  files: services.files) { [weak self, weak record] asking in
            guard let record else { return }
            record.downloads += asking ? 1 : -1
            if record.downloads == 0 { self?.settle() }
        }
        let logger = logger
        let fence = record.disk
        let tracks = tracks
        let person = record.person
        let views = record.experience.publication.views.sha256
        let tracked: @Sendable ([NuxieMachineTrack]) -> Void = { listed in
            tracks?.hand(listed, experience: id, person: person)
        }
        record.start = Task { [weak self] in
            // The world as it is when the start runs, not when the record
            // was queued: the session is opened in the same turn.
            let clear = self?.clear(for: record) ?? true
            let online = self?.currentlyOnline ?? false
            await presenter.start(event: event, values: values) { onReport in
                let now = nuxieMachineNow()
                let session = try NuxieMachineSession(plan: opened.plan, views: opened.views)
                if let kept = disk.read(place) {
                    do {
                        try session.restore(kept)
                    } catch {
                        logger.error("""
                            nux.disk \(id, privacy: .public) not taken back: \(String(describing: error), privacy: .public)
                            """)
                    }
                }
                _ = try session.clock(NuxClock(), now: now)
                _ = try session.online(online, now: now)
                _ = try session.clear(clear, now: now)
                // The disk is written only once what it is kept for is
                // said beside it, so a prune can read its tracks first.
                let edge = NuxieMachineEdge(session: session, store: store, bytes: bytes, keepDisk: { kept in
                    fence.ifOpen(describing: {
                        do {
                            try disk.describe(place, views: views)
                            return true
                        } catch {
                            logger.error("""
                                nux.disk \(id, privacy: .public) not described: \(String(describing: error), privacy: .public)
                                """)
                            return false
                        }
                    }) {
                        do {
                            try disk.write(kept, as: place)
                            return true
                        } catch {
                            logger.error("nux.disk \(id, privacy: .public) not written: \(String(describing: error), privacy: .public)")
                            return false
                        }
                    }
                }, tracked: tracked, onReport: onReport)
                return (edge, try NuxieMachineSession(plan: opened.plan, views: opened.views))
            }
            record.startReturned = true
            self?.settle()
        }
        return true
    }

    /// Give the screen to the first record, in the profile's order, that
    /// wants a page, keep it with the one that has it while it wants or
    /// shows one, and tell each presenter whether it may open a page and
    /// whether the screen is clear for it. A closing record keeps the
    /// screen while its page is up, and is never given it.
    private func giveTheScreen() {
        let ordered = inProfileOrder()
        if let owner = onScreen, !ordered.contains(where: {
            guard ObjectIdentifier($0) == owner, let claim = $0.presenter?.screenClaim else { return false }
            return claim.wants || claim.showing
        }) {
            onScreen = nil
        }
        if onScreen == nil,
           let next = ordered.first(where: { !$0.closing && $0.presenter?.screenClaim.wants == true }) {
            onScreen = ObjectIdentifier(next)
        }
        for record in ordered where !record.closing {
            guard let presenter = record.presenter else { continue }
            let mayShow = ObjectIdentifier(record) == onScreen
            if mayShow, presenter.blocked, !presenter.screenClaim.showing, let top = presentingFrom() {
                presenter.host = top
            }
            presenter.blocked = !mayShow
            presenter.world(.clear(clear(for: record)))
        }
    }

    /// The records in the profile's order, a leaving record after every
    /// listed one, and in the order queued among equals.
    private func inProfileOrder() -> [NuxRecord] {
        let listings = openListings
        let rank = { (record: NuxRecord) in listings.firstIndex { $0 === record.experience } ?? listings.count }
        return records.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Whether the screen is clear for `record`: no other record's page is
    /// showing, a closing record's included.
    private func clear(for record: NuxRecord) -> Bool {
        !records.contains { $0 !== record && $0.presenter?.screenClaim.showing == true }
    }

    /// Tell every record's presenter `word`. A closing record hears nothing.
    private func tellEach(_ word: NuxieMachineWorldWord) {
        for record in records where !record.closing { record.presenter?.world(word) }
    }

    // MARK: Files

    /// List what the profile channel wants: keep each listed publication
    /// that is the same under the same base, fetching its plan and views
    /// again if they could not be fetched; fetch the rest; and close what
    /// is no longer listed: its fetches are stopped, and it is kept until
    /// each has ended.
    private func list() {
        guard let services else { return }
        var next: [Listed] = []
        if case .listed(let publications, let base, _) = wanted {
            for publication in publications where !next.contains(where: { $0.id == publication.experienceId }) {
                if let kept = openListings.first(where: { $0.publication == publication && $0.base == base }) {
                    if kept.unfetched { refetch(kept, services: services) }
                    next.append(kept)
                } else {
                    let experience = Listed(publication: publication, base: base)
                    fetch(experience, services: services)
                    next.append(experience)
                }
            }
        }
        for gone in openListings where !next.contains(where: { $0 === gone }) {
            gone.closing = true
            gone.fetching.forEach { $0.cancel() }
        }
        listed = next + listed.filter(\.closing)
        keepStored(services)
    }

    /// Keep the stored files of every listing's publication and every
    /// record's, a closing one's included until it is over; the disk of the
    /// person on the device for each listed publication and each open
    /// record's own disk; and no other. Until a profile has been heard
    /// since the host began, and while the same person's profile is away,
    /// every file and every disk of the person on the device stays. What
    /// is named is said now, before any fetch it starts can finish, and a
    /// prune reads it as it runs, so a prune asked for earlier never
    /// removes a file named since. A disk no open record names has had its
    /// fence closed, so no write of it lands after it goes.
    private func keepStored(_ services: NuxExperienceServices) {
        let disk = disk(services)
        switch wanted {
        case .unheard, .held:
            if let here { disk.keep(person: here) }
            return
        case .withdrawn, .listed: break
        }
        // The listed person's disk of each listed publication, and each
        // record's own: another person's goes.
        var disks = records.filter { !$0.closing }.map(\.kept)
        if case .listed(_, _, let person) = wanted {
            disks += openListings.map {
                NuxDisk.Kept(person: person, experience: $0.id, plan: $0.publication.plan.sha256)
            }
        }
        // A disk of hers that would go while it holds a track not yet
        // captured stays, with its plan and views, until each is captured.
        var stored = Set<String>()
        if let here {
            for left in disk.leaving(disks, person: here)
            where holdsUncapturedTracks(left, person: here, services: services) {
                disks.append(left.kept)
                stored.insert(left.about.plan)
                stored.insert(left.about.views)
            }
        }
        let named = listed + records.map(\.experience)
        for experience in named {
            stored.insert(experience.publication.plan.sha256)
            stored.insert(experience.publication.views.sha256)
            experience.publication.assets.forEach { stored.insert($0.sha256) }
        }
        kept.name(stored)
        let files = services.files
        let kept = kept
        let before = pruning
        pruning = Task {
            await before?.value
            await files.keep(kept)
        }
        disk.keep(disks)
    }

    /// Whether `left`, a disk of the person on the device that a prune is
    /// about to remove, holds a track not yet captured in this launch: a
    /// kill may have stopped its capture, and its publication was since
    /// replaced or is no longer listed. It is read once more by a session
    /// of the plan and views it was kept for. Each track it holds is handed
    /// under its own id, and once every one of them is captured the files
    /// are kept again, so the disk goes then. A capture that failed leaves
    /// it held until a later prune hands its tracks again; a kill leaves it
    /// for the next launch. A disk whose plan or views is no longer stored,
    /// or that no session of them takes back, holds nothing that can be
    /// read: it goes, and that is logged.
    private func holdsUncapturedTracks(_ left: NuxDisk.Leaving, person: UInt64,
                                       services: NuxExperienceServices) -> Bool {
        guard let tracks else { return false }
        let experience = left.about.experience
        do {
            guard let plan = services.files.stored(left.about.plan),
                  let views = services.files.stored(left.about.views) else {
                logger.error("nux.tracks \(experience, privacy: .public): its plan and views are gone with its disk")
                return false
            }
            let session = try NuxieMachineSession(plan: plan, views: views)
            try session.restore(left.bytes)
            let listed = try session.tracks()
            guard !tracks.captured(listed, experience: experience) else { return false }
            tracks.hand(listed, experience: experience, person: person) { [weak self] captured in
                guard captured else { return }
                Task { @MainActor in
                    guard let self, let services = self.services else { return }
                    self.keepStored(services)
                }
            }
            return true
        } catch {
            logger.error("""
                nux.tracks \(experience, privacy: .public) not read from a disk that goes: \
                \(String(describing: error), privacy: .public)
                """)
            return false
        }
    }

    /// One fetch `experience` started has ended: once none runs, a closing
    /// listing is over.
    private func fetchEnded(_ experience: Listed?) {
        guard let experience else { return }
        experience.running -= 1
        if experience.running == 0, experience.closing { settle() }
    }

    /// Fetch the plan and views of `experience`, then open it; and fetch
    /// each of its pictures and fonts in the background as it is listed.
    /// Each fetch is the listing's until it ends.
    private func fetch(_ experience: Listed, services: NuxExperienceServices) {
        let publication = experience.publication
        let base = experience.base
        let files = services.files
        experience.running += 1 + publication.assets.count
        experience.fetching.append(Task { [weak self, weak experience] in
            defer { self?.fetchEnded(experience) }
            do {
                async let plan = files.ensure(key: publication.plan.key, sha256: publication.plan.sha256,
                                              sizeBytes: publication.plan.sizeBytes, base: base)
                async let views = files.ensure(key: publication.views.key, sha256: publication.views.sha256,
                                               sizeBytes: publication.views.sizeBytes, base: base)
                let (planFile, viewsFile) = try await (plan, views)
                guard !Task.isCancelled else { return }
                let planBytes = try Data(contentsOf: planFile)
                let viewsBytes = try Data(contentsOf: viewsFile)
                guard !Task.isCancelled, let self, let experience else { return }
                self.open(experience, plan: planBytes, views: viewsBytes)
            } catch {
                // Both fetches have settled here; one of them may have
                // written its file before the other failed.
                guard !Task.isCancelled else { return }
                self?.logger.error("""
                    nux.files \(publication.experienceId, privacy: .public): plan and views not on the device: \
                    \(String(describing: error), privacy: .public)
                    """)
                experience?.unfetched = true
                self?.watchConnection()
            }
        })
        for asset in publication.assets {
            experience.fetching.append(Task { [weak self, weak experience] in
                defer { self?.fetchEnded(experience) }
                do {
                    _ = try await files.ensure(key: asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
                                               base: base)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.logger.error("""
                        nux.files \(publication.experienceId, privacy: .public) \(asset.path, privacy: .public): \
                        \(String(describing: error), privacy: .public)
                        """)
                }
            })
        }
    }

    /// Fetch the files of `experience` again, after its plan and views
    /// could not be fetched.
    private func refetch(_ experience: Listed, services: NuxExperienceServices) {
        experience.unfetched = false
        experience.fetching.forEach { $0.cancel() }
        experience.fetching = []
        fetch(experience, services: services)
    }

    /// The plan and views of `experience` are on the device: read which
    /// events its client starts on, and open it from now.
    private func open(_ experience: Listed, plan: Data, views: Data) {
        do {
            let session = try NuxieMachineSession(plan: plan, views: views)
            let starts = try session.starts().filter { $0.place == .client }.map(\.event)
            experience.opened = (plan, views, Date(), Set(starts))
            logger.info("nux.open \(experience.id, privacy: .public) starts on \(starts, privacy: .public)")
            handKeptTracks(of: experience, in: session)
        } catch {
            logger.error("""
                nux.open \(experience.id, privacy: .public) refused: \(String(describing: error), privacy: .public)
                """)
        }
        settle()
    }

    /// What the device kept for the listed person on `experience` may hold
    /// tracks a kill stopped before they were captured: they go now, under
    /// the same ids, whether or not the Experience starts again. Those
    /// already captured are kept once by the queue.
    private func handKeptTracks(of experience: Listed, in session: NuxieMachineSession) {
        guard case .listed(_, _, let person) = wanted, let services, let tracks else { return }
        let place = NuxDisk.Kept(person: person, experience: experience.id, plan: experience.publication.plan.sha256)
        guard let kept = disk(services).read(place) else { return }
        do {
            try session.restore(kept)
            tracks.hand(try session.tracks(), experience: experience.id, person: person)
        } catch {
            logger.error("""
                nux.tracks \(experience.id, privacy: .public) not read from its disk: \
                \(String(describing: error), privacy: .public)
                """)
        }
    }

    // MARK: The world

    /// Watch the network path while any Experience is open or waits to fetch
    /// its plan and views again, or any record is; stop once none is.
    private func watchConnection() {
        let anyOpen = openListings.contains { $0.opened != nil || $0.unfetched }
            || records.contains { !$0.closing }
        if anyOpen, monitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let online = path.status == .satisfied
                Task { @MainActor in self?.connectionChanged(online) }
            }
            monitor.start(queue: DispatchQueue(label: "io.nuxie.sdk.nux.path"))
            self.monitor = monitor
        } else if !anyOpen, let monitor {
            monitor.cancel()
            self.monitor = nil
            online = nil
        }
    }

    /// The connection changed: tell every record, and once it is back,
    /// fetch again each plan and views that could not be fetched.
    private func connectionChanged(_ now: Bool) {
        guard monitor != nil, online != now else { return }
        online = now
        tellEach(.online(now))
        guard now, let services else { return }
        for experience in openListings where experience.unfetched { refetch(experience, services: services) }
    }

    /// Whether the device has a connection, as the path last said, or as it
    /// stands now before it has said.
    private var currentlyOnline: Bool {
        online ?? (monitor?.currentPath.status == .satisfied)
    }

    private func disk(_ services: NuxExperienceServices) -> NuxDisk {
        NuxDisk(directory: services.directory.appendingPathComponent("disk", isDirectory: true))
    }

    /// The view controller on top of the app's key window.
    package static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first { $0.activationState == .foregroundActive }?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// When a record or listing is over and leaves the host: what waits for it
/// (the host's end) goes on then.
@MainActor
private final class NuxEnding {
    private var over = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !over else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func finish() {
        over = true
        let resumed = waiting
        waiting = []
        resumed.forEach { $0.resume() }
    }
}

/// Whether a record's session may still write its disk. The host closes it
/// as the record ends or is let go, before it keeps or prunes the disks: a
/// write in flight finishes first, and none comes after.
private final class NuxDiskFence: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    private var described = false

    /// `write`'s answer once `describe` has answered true, or false, when
    /// `write` does not run: once closed, or while `describe` has not
    /// answered true. `describe` runs before each write until it has.
    func ifOpen(describing describe: () -> Bool, _ write: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return false }
        if !described { described = describe() }
        return described ? write() : false
    }

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }
}

extension NuxieMachineValue {
    /// An event's value as the machine takes it.
    init(_ value: NuxEventValue) {
        switch value {
        case .bool(let value): self = .bool(value)
        case .number(let value): self = .number(value)
        case .text(let value): self = .text(value)
        }
    }
}

extension NuxieMachineSheetStatus.Record {
    /// Over: ended, faulted or never started.
    var isFinal: Bool {
        switch self {
        case .ended, .fault, .didNotStart: true
        case .notStarted, .open: false
        }
    }
}
#endif
