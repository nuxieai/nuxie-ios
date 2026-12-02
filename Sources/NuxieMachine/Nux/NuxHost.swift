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
///   (`nux_machine_start_event`).
/// - **Starts.** Each committed event is offered to every open Experience
///   whose client starts on it, in the profile's order, with the event's
///   values by name. An event that happened before the Experience opened
///   starts nothing and is never offered again. An Experience runs one
///   record at a time: while one runs, its events are not offered, and that
///   holds for a record of an earlier publication of it, still running after
///   the profile listed a new one.
/// - **One record.** Each start opens a session from the plan and views,
///   hands it what the device kept on disk ([`NuxDisk`]), tells it the
///   person's clock, the connection and whether the screen is clear, and
///   starts it in a presenter of its own. After every call that delivers
///   something the session's disk is written again.
/// - **One page at a time.** The screen goes to the first Experience, in the
///   profile's order, that wants to show a page, and stays with it while it
///   wants one or shows one. Every other Experience is told the screen is
///   not clear while that one shows a page, and opens no page of its own:
///   nothing is queued, and what it shows when the screen comes back is
///   what its record shows then.
/// - **The world.** The connection comes from the network path; the clock is
///   handed in again when the phone's time zone changes. Each presenter
///   says itself whether the person is in the app.
///
/// A page opens once every picture and font the publication's views draw
/// is on the device; until then it shows the loading screen, and the
/// recovery screen if a file fails. That is a step on the way to drawing a
/// page before its files are in.
@MainActor
package final class NuxHost: NuxExperienceRunner {
    /// One listed Experience.
    private final class Listed {
        let publication: NuxPublication
        let base: URL
        /// Its plan and views once both are on the device, the moment it
        /// opened, and the events its client starts on.
        var opened: (plan: Data, views: Data, at: Date, starts: Set<String>)?
        var presenter: NuxieMachineSheetPresenter?
        var claim = NuxieMachineScreenClaim(wants: false, showing: false)
        var final = false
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

    private let presentingFrom: @MainActor () -> UIViewController?
    private var services: NuxExperienceServices?
    private var latest: (publications: [NuxPublication], base: URL)?
    /// The latest admission the profile channel handed in.
    private var admission: UInt64 = 0
    /// The listed Experiences, in the profile's order.
    private var listed: [Listed] = []
    /// Experiences no longer listed whose record still runs, until it ends.
    private var leaving: [Listed] = []
    /// The Experience that has the screen.
    private var onScreen: ObjectIdentifier?
    /// The start of the record launched last, which the next one waits for.
    private var starting: Task<Void, Never>?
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
        if let latest { list(latest.publications, base: latest.base) }
    }

    package func profile(_ publications: [NuxPublication], assetBase: URL, admission: UInt64) async {
        guard heard(admission) else { return }
        latest = (publications, assetBase)
        guard services != nil else { return }
        list(publications, base: assetBase)
    }

    package func withdraw(admission: UInt64) async {
        guard heard(admission) else { return }
        latest = nil
        guard services != nil else { return }
        list([], base: nil)
    }

    package func end() async {
        for experience in listed + leaving {
            experience.fetching.forEach { $0.cancel() }
            experience.presenter?.end()
            experience.presenter = nil
        }
        listed = []
        leaving = []
        onScreen = nil
        starting = nil
        latest = nil
        admission = 0
        monitor?.cancel()
        monitor = nil
        online = nil
        if let timeZoneObserver { NotificationCenter.default.removeObserver(timeZoneObserver) }
        timeZoneObserver = nil
        services = nil
    }

    /// Whether a call of `admission` is the latest admission's: one numbered
    /// below the latest heard is from an admission since superseded.
    private func heard(_ admission: UInt64) -> Bool {
        guard admission >= self.admission else { return false }
        self.admission = admission
        return true
    }

    package func offer(_ event: NuxEvent) async {
        guard let services else { return }
        let values = event.values.sorted { $0.key < $1.key }.map { name, value in
            NuxieMachineNamedValue(name: name, value: NuxieMachineValue(value))
        }
        for experience in listed {
            guard let opened = experience.opened, event.at >= opened.at, opened.starts.contains(event.name),
                  experience.presenter == nil,
                  !leaving.contains(where: { $0.id == experience.id && $0.presenter != nil }) else { continue }
            launch(experience, opened: opened, event: event.name, values: values, services: services)
        }
    }

    // MARK: Files

    /// List `publications`, whose files are under `base`: keep each
    /// Experience whose publication is the same, fetching its plan and views
    /// again if they could not be fetched; fetch the rest; and let go of what
    /// is no longer listed.
    private func list(_ publications: [NuxPublication], base: URL?) {
        guard let services else { return }
        var next: [Listed] = []
        for publication in publications where !next.contains(where: { $0.id == publication.experienceId }) {
            guard let base else { break }
            if let kept = listed.first(where: { $0.publication == publication && $0.base == base }) {
                if kept.unfetched { refetch(kept, services: services) }
                next.append(kept)
            } else {
                let experience = Listed(publication: publication, base: base)
                fetch(experience, services: services)
                next.append(experience)
            }
        }
        for gone in listed where !next.contains(where: { $0 === gone }) {
            gone.fetching.forEach { $0.cancel() }
            if gone.presenter != nil { leaving.append(gone) }
        }
        listed = next
        keepFiles(services)
        disk(services).keep(listed.map { ($0.id, $0.publication.plan.sha256) })
        screenChanged()
    }

    /// Keep the stored files every listed publication names, and no other.
    private func keepFiles(_ services: NuxExperienceServices) {
        var stored = Set<String>()
        for experience in listed {
            stored.insert(experience.publication.plan.sha256)
            stored.insert(experience.publication.views.sha256)
            experience.publication.assets.forEach { stored.insert($0.sha256) }
        }
        let files = services.files
        Task { await files.keep(stored) }
    }

    /// A fetch of a publication no longer listed came in after the files
    /// were last kept: keep them again, so what it wrote goes.
    private func fetchedAfterUnlisted() {
        guard let services else { return }
        keepFiles(services)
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
        watchConnection()
    }

    // MARK: Records

    /// Start a record of `experience` on `event`, in a presenter of its own.
    private func launch(_ experience: Listed, opened: (plan: Data, views: Data, at: Date, starts: Set<String>),
                        event: String, values: [NuxieMachineNamedValue], services: NuxExperienceServices) {
        guard let host = presentingFrom() else {
            logger.error("nux.start \(experience.id, privacy: .public) on \(event, privacy: .public): no window")
            return
        }
        let presenter = NuxieMachineSheetPresenter(host: host) { [weak self, weak experience] status in
            guard let self, let experience else { return }
            experience.final = status.record.isFinal
            self.screenChanged()
        }
        presenter.onScreenClaim = { [weak self, weak experience] claim in
            guard let self, let experience else { return }
            experience.claim = claim
            self.screenChanged()
        }
        presenter.blocked = true
        experience.presenter = presenter
        experience.final = false
        let disk = disk(services)
        let id = experience.id
        let planHash = experience.publication.plan.sha256
        let store = NuxStore(service: services.store)
        let bytes = NuxByteSource(publication: experience.publication, base: experience.base, files: services.files)
        let clear = clear(for: experience)
        let online = currentlyOnline
        let logger = logger
        // Records start one after another, in the order they were launched:
        // the profile's order for one event. So each record's first claim
        // on the screen is heard before a later one's, however long its
        // start takes.
        let previous = starting
        starting = Task {
            await previous?.value
            await presenter.start(event: event, values: values) { onReport in
                let now = nuxieMachineNow()
                let session = try NuxieMachineSession(plan: opened.plan, views: opened.views)
                if let kept = disk.read(experience: id, plan: planHash) {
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
                    do {
                        try disk.write(kept, experience: id, plan: planHash)
                    } catch {
                        logger.error("nux.disk \(id, privacy: .public) not written: \(String(describing: error), privacy: .public)")
                    }
                }, onReport: onReport)
                return (edge, try NuxieMachineSession(plan: opened.plan, views: opened.views))
            }
        }
    }

    // MARK: The screen and the world

    /// Give the screen to the first Experience that wants a page, keep it
    /// with the one that has it while it wants or shows one, tell each
    /// presenter whether it may open a page and whether the screen is clear
    /// for it, and let go of each presenter whose record is over and shows
    /// nothing.
    private func screenChanged() {
        let all = listed + leaving
        if let owner = onScreen, !all.contains(where: {
            ObjectIdentifier($0) == owner && $0.presenter != nil && ($0.claim.wants || $0.claim.showing)
        }) {
            onScreen = nil
        }
        if onScreen == nil, let next = all.first(where: { $0.presenter != nil && $0.claim.wants }) {
            onScreen = ObjectIdentifier(next)
        }
        for experience in all {
            guard let presenter = experience.presenter else { continue }
            if experience.final, !experience.claim.showing {
                experience.presenter = nil
                experience.claim = NuxieMachineScreenClaim(wants: false, showing: false)
                continue
            }
            let mayShow = ObjectIdentifier(experience) == onScreen
            if mayShow, presenter.blocked, !experience.claim.showing, let top = presentingFrom() {
                presenter.host = top
            }
            presenter.blocked = !mayShow
            presenter.world(.clear(clear(for: experience)))
        }
        leaving.removeAll { $0.presenter == nil }
        if all.contains(where: { $0.presenter == nil && ObjectIdentifier($0) == onScreen }) { onScreen = nil }
        watchConnection()
    }

    /// Whether the screen is clear for `experience`: no other Experience's
    /// page is showing.
    private func clear(for experience: Listed) -> Bool {
        guard let owner = onScreen, owner != ObjectIdentifier(experience) else { return true }
        return !(listed + leaving).contains { ObjectIdentifier($0) == owner && $0.claim.showing }
    }

    /// Tell every running record `word`.
    private func tellEach(_ word: NuxieMachineWorldWord) {
        for experience in listed + leaving { experience.presenter?.world(word) }
    }

    /// Watch the network path while any Experience is open or waits to fetch
    /// its plan and views again, or a record of one no longer listed still
    /// runs; stop once none is.
    private func watchConnection() {
        let anyOpen = listed.contains { $0.opened != nil || $0.unfetched }
            || leaving.contains { $0.presenter != nil }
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

    /// The connection changed: tell every running record, and once it is
    /// back, fetch again each plan and views that could not be fetched.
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
