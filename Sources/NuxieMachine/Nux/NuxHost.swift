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
///   disk is written again, until the record ends or is let go. A record is
///   over once its session has ended and it shows nothing, or, still
///   queued, once its publication is no longer listed.
/// - **Whose it is.** Identity tells the host who is on the device as it
///   changes, before anything else hears of it ([`personIs(_:)`]). Every
///   record, every disk, the listing and every event carry the key of the
///   person they belong to, read once, where that work began. When someone
///   else is here, every record of anyone else ends at once, as after a
///   kill: its pages go, its session is let go with no ending reported, and
///   its disk goes. Her listing goes with it, its fetches stopped, as if her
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
///   what its record shows then. A page of a record ended at once that
///   must wait for a transition before it can go still holds the screen:
///   until it is down, no record shows a page and the screen is clear for
///   none.
/// - **The world.** The connection comes from the network path; the clock is
///   handed in again when the phone's time zone changes. Each presenter
///   says itself whether the person is in the app.
///
/// Every record changes state in one place, [`settle()`], run after every
/// change: a profile listed or withdrawn, an event offered, a record's
/// report, a page wanted or shown, the end.
///
/// A page opens once every picture and font the publication's views draw
/// is on the device; until then it shows the loading screen, and the
/// recovery screen if a file fails. That is a step on the way to drawing a
/// page before its files are in.
@MainActor
package final class NuxHost: NuxExperienceRunner {
    /// One listed publication: its files and, once its plan and views are
    /// on the device, the moment it opened and the events its client starts
    /// on.
    private final class Listed {
        let publication: NuxPublication
        let base: URL
        var opened: (plan: Data, views: Data, at: Date, starts: Set<String>)?
        var fetching: [Task<Void, Never>] = []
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
    /// while its publication is no longer listed.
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
    /// The presenters of records ended at once whose pages are still up,
    /// each waiting for a transition to end before it can go: no record
    /// shows a page, and the screen is clear for none, until they are down.
    private var going: [NuxieMachineSheetPresenter] = []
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
        let starts = records.compactMap(\.start)
        endingAll = true
        settle()
        let fetches = listed.flatMap(\.fetching)
        fetches.forEach { $0.cancel() }
        listed = []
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
        // included. Once each has, nothing of this setup runs.
        await files.close()
        for fetch in fetches { await fetch.value }
        for start in starts { await start.value }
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
        going.removeAll { !$0.screenClaim.showing }
        guard let services else { return }
        // Every record ends at once, and its pages go.
        if endingAll {
            endingAll = false
            for record in records {
                record.disk.close()
                endAtOnce(record)
            }
            records = []
            onScreen = nil
            keepStored(services)
        }
        // A record of anyone but the person on the device ends at once, as
        // after a kill: its pages go, its session is let go with nothing
        // reported, and its disk goes with the prune.
        if let here, records.contains(where: { $0.person != here }) {
            let departing = records.filter { $0.person != here }
            for record in departing {
                record.disk.close()
                endAtOnce(record)
                if onScreen == ObjectIdentifier(record) { onScreen = nil }
            }
            records.removeAll { record in departing.contains { $0 === record } }
            keepStored(services)
        }
        // queued: each offered event committed for the person whose
        // profile is listed, while she is the person on the device, queues
        // a record for her of every open Experience whose client starts on
        // it, in the profile's order, unless that Experience has a record
        // already. An event of anyone else queues nothing.
        if case .listed(_, _, let person) = wanted, person == here {
            for offer in offers where offer.person == person {
                for experience in listed {
                    guard let opened = experience.opened, offer.at >= opened.at,
                          opened.starts.contains(offer.name),
                          !records.contains(where: { $0.id == experience.id }) else { continue }
                    records.append(NuxRecord(experience: experience, person: person,
                                             phase: .queued(event: offer.name, values: offer.values)))
                }
            }
        }
        offers = []
        // starting to started: its session answered the start, or the
        // start returned without one.
        for record in records {
            guard case .starting = record.phase, let presenter = record.presenter else { continue }
            if case .notStarted = presenter.status.record, !record.startReturned { continue }
            record.phase = .started
        }
        // over: a queued record whose publication is no longer listed, and
        // a started one whose session has ended and that shows nothing.
        let over = records.filter(isOver)
        over.forEach { $0.disk.close() }
        if !over.isEmpty {
            records.removeAll { record in over.contains { $0 === record } }
            if over.contains(where: { record in !listed.contains { $0 === record.experience } }) {
                keepStored(services)
            }
        }
        // queued to starting: one at a time, in the order queued.
        if !records.contains(where: { if case .starting = $0.phase { true } else { false } }),
           let next = records.first(where: { if case .queued = $0.phase { true } else { false } }) {
            if !start(next, services: services) {
                next.disk.close()
                records.removeAll { $0 === next }
                settleAgain = true
            }
        }
        giveTheScreen()
        watchConnection()
    }

    /// End `record`'s presenter at once, and keep it while a page of its
    /// stays up until a transition ends.
    private func endAtOnce(_ record: NuxRecord) {
        guard let presenter = record.presenter else { return }
        presenter.end()
        if presenter.screenClaim.showing { going.append(presenter) }
    }

    private func isOver(_ record: NuxRecord) -> Bool {
        switch record.phase {
        case .queued:
            return !listed.contains { $0 === record.experience }
        case .starting:
            return false
        case .started:
            guard let presenter = record.presenter else { return true }
            let status = presenter.status.record
            let ended: Bool
            if case .notStarted = status { ended = true } else { ended = status.isFinal }
            return ended && !presenter.screenClaim.showing
        }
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
        let store = NuxStore(service: services.store)
        let bytes = NuxByteSource(publication: record.experience.publication, base: record.experience.base,
                                  files: services.files) { [weak self] sha256 in self?.fetchedForAPage(sha256) }
        let logger = logger
        let fence = record.disk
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
                let edge = NuxieMachineEdge(session: session, store: store, bytes: bytes, keepDisk: { kept in
                    fence.ifOpen {
                        do {
                            try disk.write(kept, as: place)
                        } catch {
                            logger.error("nux.disk \(id, privacy: .public) not written: \(String(describing: error), privacy: .public)")
                        }
                    }
                }, onReport: onReport)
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
    /// whether the screen is clear for it.
    private func giveTheScreen() {
        let ordered = inProfileOrder()
        if let owner = onScreen, !ordered.contains(where: {
            guard ObjectIdentifier($0) == owner, let claim = $0.presenter?.screenClaim else { return false }
            return claim.wants || claim.showing
        }) {
            onScreen = nil
        }
        if onScreen == nil, let next = ordered.first(where: { $0.presenter?.screenClaim.wants == true }) {
            onScreen = ObjectIdentifier(next)
        }
        for record in ordered {
            guard let presenter = record.presenter else { continue }
            let mayShow = going.isEmpty && ObjectIdentifier(record) == onScreen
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
        let rank = { (record: NuxRecord) in self.listed.firstIndex { $0 === record.experience } ?? self.listed.count }
        return records.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Whether the screen is clear for `record`: no other record's page is
    /// showing, and no page of a record ended at once is still going.
    private func clear(for record: NuxRecord) -> Bool {
        going.isEmpty && !records.contains { $0 !== record && $0.presenter?.screenClaim.showing == true }
    }

    /// Tell every record's presenter `word`.
    private func tellEach(_ word: NuxieMachineWorldWord) {
        for record in records { record.presenter?.world(word) }
    }

    // MARK: Files

    /// List what the profile channel wants: keep each listed publication
    /// that is the same under the same base, fetching its plan and views
    /// again if they could not be fetched; fetch the rest; and let go of
    /// what is no longer listed.
    private func list() {
        guard let services else { return }
        var next: [Listed] = []
        if case .listed(let publications, let base, _) = wanted {
            for publication in publications where !next.contains(where: { $0.id == publication.experienceId }) {
                if let kept = listed.first(where: { $0.publication == publication && $0.base == base }) {
                    if kept.unfetched { refetch(kept, services: services) }
                    next.append(kept)
                } else {
                    let experience = Listed(publication: publication, base: base)
                    fetch(experience, services: services)
                    next.append(experience)
                }
            }
        }
        for gone in listed where !next.contains(where: { $0 === gone }) {
            gone.fetching.forEach { $0.cancel() }
        }
        listed = next
        keepStored(services)
    }

    /// Keep the stored files of every listed publication and every record's
    /// publication, the disk of the person on the device for each listed
    /// publication and each record's own disk, and no other. Until a
    /// profile has been heard since the host began, and while the same
    /// person's profile is away, every file and every disk of the person on
    /// the device stays. What is named is said now, before any fetch it
    /// starts can finish, and a prune reads it as it runs, so a prune asked
    /// for earlier never removes a file named since. A disk no record names
    /// has had its fence closed, so no write of it lands after it goes.
    private func keepStored(_ services: NuxExperienceServices) {
        let disk = disk(services)
        switch wanted {
        case .unheard, .held:
            if let here { disk.keep(person: here) }
            return
        case .withdrawn, .listed: break
        }
        let named = listed + records.map(\.experience)
        var stored = Set<String>()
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
        // The listed person's disk of each listed publication, and each
        // record's own: another person's goes.
        var disks = records.map(\.kept)
        if case .listed(_, _, let person) = wanted {
            disks += listed.map {
                NuxDisk.Kept(person: person, experience: $0.id, plan: $0.publication.plan.sha256)
            }
        }
        disk.keep(disks)
    }

    /// A fetch of a publication no longer listed settled after the files
    /// were last kept: keep them again, so what it wrote goes.
    private func fetchedAfterUnlisted() {
        guard let services else { return }
        keepStored(services)
    }

    /// A page's session fetched the file with `sha256`, which the
    /// background fetch could not: keep the files again if nothing names it
    /// now, so a file whose publication went while it was fetched goes.
    private func fetchedForAPage(_ sha256: String) {
        guard let services, !kept.names(sha256) else { return }
        keepStored(services)
    }

    /// Fetch the plan and views of `experience`, then open it; and fetch
    /// each of its pictures and fonts in the background as it is listed.
    private func fetch(_ experience: Listed, services: NuxExperienceServices) {
        let publication = experience.publication
        let base = experience.base
        let files = services.files
        experience.fetching.append(Task { [weak self, weak experience] in
            do {
                async let plan = files.ensure(key: publication.plan.key, sha256: publication.plan.sha256,
                                              sizeBytes: publication.plan.sizeBytes, base: base)
                async let views = files.ensure(key: publication.views.key, sha256: publication.views.sha256,
                                               sizeBytes: publication.views.sizeBytes, base: base)
                let (planFile, viewsFile) = try await (plan, views)
                if Task.isCancelled {
                    self?.fetchedAfterUnlisted()
                    return
                }
                let planBytes = try Data(contentsOf: planFile)
                let viewsBytes = try Data(contentsOf: viewsFile)
                guard !Task.isCancelled, let self, let experience else { return }
                self.open(experience, plan: planBytes, views: viewsBytes)
            } catch {
                // Both fetches have settled here; one of them may have
                // written its file before the other failed.
                if Task.isCancelled {
                    self?.fetchedAfterUnlisted()
                    return
                }
                self?.logger.error("""
                    nux.files \(publication.experienceId, privacy: .public): plan and views not on the device: \
                    \(String(describing: error), privacy: .public)
                    """)
                experience?.unfetched = true
                self?.watchConnection()
            }
        })
        for asset in publication.assets {
            experience.fetching.append(Task { [weak self] in
                do {
                    _ = try await files.ensure(key: asset.key, sha256: asset.sha256, sizeBytes: asset.sizeBytes,
                                               base: base)
                    if Task.isCancelled { self?.fetchedAfterUnlisted() }
                } catch {
                    if Task.isCancelled {
                        self?.fetchedAfterUnlisted()
                        return
                    }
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
        } catch {
            logger.error("""
                nux.open \(experience.id, privacy: .public) refused: \(String(describing: error), privacy: .public)
                """)
        }
        settle()
    }

    // MARK: The world

    /// Watch the network path while any Experience is open or waits to fetch
    /// its plan and views again, or any record is; stop once none is.
    private func watchConnection() {
        let anyOpen = listed.contains { $0.opened != nil || $0.unfetched } || !records.isEmpty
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
        for experience in listed where experience.unfetched { refetch(experience, services: services) }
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

/// Whether a record's session may still write its disk. The host closes it
/// as the record ends or is let go, before it keeps or prunes the disks: a
/// write in flight finishes first, and none comes after.
private final class NuxDiskFence: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true

    func ifOpen(_ write: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if open { write() }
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
