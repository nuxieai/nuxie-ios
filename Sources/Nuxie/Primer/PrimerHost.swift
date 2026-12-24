#if NUX_MACHINE_ENABLED && canImport(NuxMachine) && os(iOS) && !targetEnvironment(macCatalyst) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import Foundation
import Network
import Nux
import NuxMachine
import os
import UIKit

/// The one owner of the Nux Experiences on this device: it runs each
/// Experience an admitted profile lists, from that publication's plan and
/// views, as `Nuxie` hands them in ([`PrimerExperienceRunner`]).
///
/// - **Files.** As a profile lists a publication, its plan and views are
///   fetched first, then each picture and font in the background
///   ([`PrimerFiles`]). Once the plan and views are on the device the
///   Experience is open: a session reads which events its client starts on
///   (`NuxMachineSession.startEvents`). The files and disks of publications no
///   longer listed go once a profile says so: not before a profile has
///   been heard since the host began, and not while the same person's
///   profile is away.
/// - **Devices.** As an Experience opens for the person whose profile is
///   listed, the host opens its device ([`PrimerDevice`]): one session for
///   her and that publication's plan, alive for the process, handed what
///   the device kept on disk for her ([`PrimerDisk`]) and told her clock, the
///   connection and whether the screen is clear. The device walks the
///   launch with the server at once, and again as she comes back, leaves
///   or the connection returns; its disk is written after every call that
///   delivers something, until it goes. A publication whose views change
///   with the same plan gets a new device on the same disk, once no record
///   runs on the old one.
/// - **Records.** Each committed event of the person on the device, whose
///   profile is listed, queues a record for her of every open Experience
///   whose client starts on it, in the profile's order, with the event's
///   values by name; a copy the server gives a device that held none
///   queues one too. An event that happened before the Experience opened
///   queues nothing. An Experience has one record at a time, a record of
///   an earlier publication of it still running included. Records start
///   one at a time, in the order queued, each once its device's launch has
///   asked the server whether its copy is current and heard back, failed,
///   or waited [`launchAskWait`] for it; then it runs on what the phone
///   knows. Only the launch's ask holds a record. Each start lends the device's session to an edge in a presenter
///   of its own, until the record is over.
/// - **Tracks.** A `track` a record's client made is an event in the SDK's
///   own queue ([`PrimerTracks`], [`PrimerTrackService`]), captured with an id
///   its parts give ([`PrimerTrackID`]) and the moment it was made. The host
///   reads the tracks a session lists only from a disk that holds them:
///   after each write of a device's disk ([`PrimerDevice`]), by a record's
///   edge or by the device's own calls, and from the disk kept
///   for the listed person as each Experience opens, and from each of her
///   disks a prune is about to remove, by the plan and views said beside
///   it; such a disk stays until each of its tracks is captured. A disk is
///   written only once that is said. A kill before the disk write loses the track from the disk and the
///   queue alike; a kill after it loses nothing, as the next launch reads
///   the disk, whether its publication is still listed or not, and captures
///   the same track under the same id. The device hands in the server's
///   answer to a report, which takes the tracks it carried out of the
///   disk, only once each is captured. The capture runs after the delivery,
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
///   handed in again when the phone's time zone changes. Whether the person
///   is in the app comes from the SDK's lifecycle ([`presence(here:)`]):
///   each device tells its session, through its record's presenter while
///   one runs.
///
/// Every record changes state in one place, [`settle()`], run after every
/// change: a profile listed or withdrawn, an event offered, a copy given, a
/// device's ask settled, a record's report, a page wanted, shown or down, a
/// fetch ended, the end.
///
/// A page opens once every picture and font the publication's views draw
/// is on the device; until then it shows the loading screen, and the
/// recovery screen if a file fails. That is a step on the way to drawing a
/// page before its files are in.
/// Classification for whether a cached experience may start immediately on
/// Frame 0, wait bounded by `launchAskWait`, or fail closed until a live
/// server answer arrives.
package enum PrimerLaunchStartPolicy: Equatable, Sendable {
    /// Proven independent of unresolved server answers across entry conditions,
    /// entry actions, and startup-reachable tasks: starts immediately on warm
    /// cache with zero `launchAskWait` blocking and reconciles reactively when
    /// `/v1/sync` lands.
    case clientReady
    /// Default pre-repin policy: waits for the device's launch ask to settle
    /// (instant 1-RTT bootstrap answer reuse when online, or `launchAskWait`
    /// fallback when offline or when no per-plan answer is returned).
    case defaultLaunchWait
    /// Explicitly server-gated: requires a live server answer admitted into the
    /// active machine session before executing entry actions, failing closed on
    /// timeout, sync failure, or post-fault session renewal until a live answer
    /// arrives.
    case serverGated
}

@MainActor
package final class PrimerHost: PrimerExperienceRunner {
    /// One listed publication: its files and, once its plan is on the device,
    /// the moment it opened and the events its client starts on. Once the
    /// profile no longer lists it, it is closing: its fetches are stopped, and
    /// it is kept, naming its files and starting nothing, until every fetch it
    /// started has ended.
    @MainActor
    private final class Listed {
        let publication: PrimerPublication
        let base: URL
        var opened: (
            plan: Data,
            planHandle: NuxMachinePlanHandle,
            at: Date,
            starts: Set<String>,
            eventStartPolicies: [String: PrimerLaunchStartPolicy]
        )?
        var launchStartPolicy: PrimerLaunchStartPolicy = .defaultLaunchWait
        var fetching: [Task<Void, Never>] = []
        /// The fetches it started that have not ended.
        var running = 0
        /// The profile no longer lists it.
        var closing = false
        let ending = PrimerEnding()
        /// Its plan could not be fetched; it is fetched again when the
        /// connection comes back or a profile lists it again.
        var unfetched = false

        init(publication: PrimerPublication, base: URL) {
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
    private final class PrimerRecord {
        enum Phase {
            /// Waiting its turn to start, on `beginning`: an event with its
            /// values, or a copy the server gave.
            case queued(NuxMachineBeginning)
            /// Its presenter is starting it.
            case starting
            /// Its session has answered the start: the record runs, or is
            /// over.
            case started
        }

        let experience: Listed
        /// Monotonic per-record UUID that cannot be reused across deallocations,
        /// binding one-shot startup metrics strictly to the first presented record.
        let instanceId = UUID()
        /// The person it runs for: what it keeps on disk is hers.
        let person: UInt64
        var phase: Phase
        var presenter: NuxMachineSheetPresenter?
        /// The device whose session it runs on, once it starts.
        var device: PrimerDevice?
        var start: Task<Void, Never>?
        /// Its presenter's start has returned: heard by the next settle.
        var startReturned = false
        /// It was ended at once: a person change, a clear or the host's end.
        var closing = false
        /// Files its page asked for whose asks are not over.
        var downloads = 0
        let ending = PrimerEnding()
        /// It began from a copy the server gave, not from an event.
        let fromCopy: Bool
        /// For `deviceSync` copies, the offered server record `(id, generation)` to
        /// revalidate immediately before starting.
        let offeredCopyIdentity: (id: UInt64, generation: UInt32)?
        /// Unplaceable islands already reported for this record's showing,
        /// deduped once per `(shown, box)` and reset automatically on a new record.
        var unplacedIslands: Set<NuxMachineUnplacedIsland> = []
        /// Active App-to-Web surface session ID opened by this record while waiting on web.
        var pendingWebSessionId: String?
        /// Whether this record emitted `openWebSurface` and is waiting for resume or cancel.
        var waitingForWebSurface = false
        /// In-flight task preparing and opening a hosted web surface session.
        var openWebSurfaceTask: Task<Void, Never>?
        /// Uptime timestamp when this record's Screen-1 media finished loading,
        /// retained so `PrimerStartupMetrics.recordScreen1MediaComplete` is
        /// attributed solely to the first presented experience.
        var screen1MediaCompletedUptimeNanos: UInt64?
        /// Whether this queued record has already recorded a blocking sync wait
        /// in `PrimerStartupMetrics` so repeated `settle()` passes count once.
        var recordedBlockingSyncWait = false

        init(experience: Listed, person: UInt64, phase: Phase,
             offeredCopyIdentity: (id: UInt64, generation: UInt32)? = nil) {
            self.experience = experience
            self.person = person
            self.phase = phase
            if case .queued(.copy) = phase { fromCopy = true } else { fromCopy = false }
            self.offeredCopyIdentity = offeredCopyIdentity
        }

        /// It began from a copy and has not opened: its start has not been
        /// answered, or started nothing (a copy of none). An event that
        /// meets it waits for it to be over or open
        /// ([`PrimerHost.settleOnce()`]).
        var copyNotOpen: Bool {
            guard fromCopy else { return false }
            guard let presenter else { return true }
            switch presenter.status.record {
            case .notStarted, .didNotStart: return true
            case .open, .ended, .fault: return false
            }
        }

        var id: String { experience.id }

        /// The file its disk is kept in.
        var kept: PrimerDisk.Kept {
            PrimerDisk.Kept(person: person, experience: id, plan: experience.publication.plan.sha256)
        }
    }

    /// An event offered and not yet settled, and the person it was
    /// committed for. One kept for a later settle names the one Experience
    /// it still waits for; a new one names none.
    private struct Offer {
        let name: String
        let at: Date
        let values: [NuxMachineNamedValue]
        let person: UInt64
        var experience: String?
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
        case listed(publications: [PrimerPublication], base: URL, person: UInt64)
    }

    private let presentingFrom: @MainActor () -> UIViewController?
    private var services: PrimerExperienceServices?
    private var wanted = Wanted.unheard
    /// Who is on the device, as identity last said, or as the first
    /// profile says until identity has.
    private var here: UInt64?
    /// Current distinct ID for `here` when supplied via `personIs(_:distinctId:)`.
    private var hereDistinctId: String?
    /// Distinct IDs accepted for `here` (the current `hereDistinctId`, plus a prior
    /// anonymous alias for the SAME `here` key until the server confirms the signed-in ID).
    private var hereAllowedDistinctIds: Set<String> = []
    /// Owner token for the currently registered `deviceSync` `haveProvider`.
    private var deviceSyncProviderOwner: UUID?
    /// Active `deviceSync` install UUID observed by the host, used to retire old sessions
    /// and discard old-install refusals when `resetInstall` replaces the install UUID.
    private var activeDeviceInstallId: UUID?
    /// Experience ID queued by a remote W25 `show_experience` command while waiting for
    /// its publication catalog entry and plan binary to open.
    private var pendingPreviewExperienceId: String?
    /// Monotonic token incremented for each `presentPreviewExperience` request and host
    /// clear/end so superseded requests cannot overwrite a newer target after awaiting sync state.
    private var pendingPreviewRequestToken: UInt64 = 0
    /// In-flight teardown/presentation task draining `pendingPreviewExperienceId` once its
    /// target listing is open and any currently showing Experience has finished dismissing.
    private var previewPresentationTask: Task<Void, Never>?
    private var previewPresentationTaskToken: UInt64 = 0
    private struct VerifiedCatalogCacheKey: Equatable {
        let published: SyncPublished
        let defaultEnvironment: String
        let trustRoots: [PrimerPinnedPublicKey]

        static func == (lhs: Self, rhs: Self) -> Bool {
            PrimerBundleSignatureVerifier.utf8Equal(lhs.defaultEnvironment, rhs.defaultEnvironment)
                && Self.pinsByteEqual(lhs.trustRoots, rhs.trustRoots)
                && lhs.published.isByteEqual(to: rhs.published)
        }

        private static func pinsByteEqual(
            _ lhs: [PrimerPinnedPublicKey],
            _ rhs: [PrimerPinnedPublicKey]
        ) -> Bool {
            guard lhs.count == rhs.count else { return false }
            for (a, b) in zip(lhs, rhs) {
                guard PrimerBundleSignatureVerifier.utf8Equal(a.keyId, b.keyId),
                      a.publicKeyBytes == b.publicKeyBytes else {
                    return false
                }
            }
            return true
        }
    }
    /// Cached verified publications for the last applied `SyncPublished` snapshot
    /// and trust configuration so unchanged sync responses do not re-verify Ed25519
    /// signatures on `@MainActor`.
    private var verifiedCatalogCache: (key: VerifiedCatalogCacheKey, publications: [PrimerPublication])?
    /// `true` while the currently applied `SyncPublished` snapshot dropped one or
    /// more entries during decoding or Ed25519 verification; protects omitted
    /// experiences' disks and cached files while still pruning superseded
    /// versions of verified experiences.
    private var catalogIncomplete = false
    /// `true` while the currently applied `SyncPublished` snapshot came from an
    /// unconfirmed startup Edge fallback; keeps every session disk of the active
    /// person intact until `/v1/sync` confirms the authoritative catalog.
    private var catalogProvisional = false
    /// Last verified file hashes (`plan` + `assets`) for experiences omitted by
    /// a partial catalog update after partial mode began, so their cached assets
    /// stay protected until a confirmed replacement or complete catalog arrives.
    private var retainedOmittedFiles: [String: Set<String>] = [:]
    /// Highest `SyncStateSnapshot.stateSequence` applied by `applyDeviceState`, preventing
    /// stale reads from rolling back newer streamed publications.
    private var lastAppliedStateSequence: UInt64 = 0
    /// Stable UUID of the first `PrimerRecord` that reported `onFirstScreenOpened`,
    /// binding `tScreen1MediaCompleteMs` strictly to that presented experience.
    private var firstPresentedRecordId: UUID?
    /// Inline-ingestion protection epoch captured when the currently listed catalog was
    /// admitted, passed to `PrimerFiles.keep(_:inlineEpoch:)` so prunes queued before a
    /// newer catalog lands cannot delete its freshly ingested inline blobs.
    private var appliedInlineEpoch: UInt64 = 0
    /// When `true`, `keepStored` bypasses uncaptured-track preservation and wipes all disks
    /// immediately (used for `410 Gone` tombstones and install resets).
    private var wipeDisksWithoutPreservingTracks = false
    /// The latest admission the profile channel handed in.
    private var admission: UInt64 = 0
    /// The listed publications, in the profile's order.
    private var listed: [Listed] = []
    /// The records, in the order queued.
    private var records: [PrimerRecord] = []
    /// The devices open now, by person, Experience and plan.
    private var devices: [PrimerDisk.Kept: PrimerDevice] = [:]
    /// The server's refusal of each person this launch, shared by the
    /// devices of all her Experiences and kept as a device is made again.
    private var refusals: [UInt64: PrimerRefusal] = [:]
    /// Whether the person is in the app, as the SDK's lifecycle last said.
    private var appHere = true
    /// How many records the host has started, for checks.
    package private(set) var recordsStarted = 0
    /// How many started records completed handoff and executed `presenter.start`
    /// without deferring for server admission, for checks.
    package private(set) var recordsExecuted = 0
    private var offers: [Offer] = []
    /// Every record ends at the next settle: the person changed, the
    /// profiles were cleared, or the host ends.
    private var endingAll = false
    /// The record that has the screen.
    private var onScreen: ObjectIdentifier?
    /// The stored files the host names now, which a prune reads as it runs.
    private let kept = PrimerKeptFiles()
    /// The latest prune of the stored files. Each waits for the one before,
    /// and the end waits for the last.
    private var pruning: Task<Void, Never>?
    private var settling = false
    private var settleAgain = false
    private var monitor: NWPathMonitor?
    private var online: Bool?
    private var timeZoneObserver: NSObjectProtocol?
    /// Where the records' tracks go while the host is begun.
    private var tracks: PrimerTracks?
    /// Her profile requests and the answers they brought, in memory only.
    private let rounds = PrimerProfileRounds()
    /// Subscription to `SyncCoordinator.stateUpdates` when backed by `deviceSync`.
    private var deviceStateTask: Task<Void, Never>?
    /// Initial snapshot received from `deviceSync` before the first `personIs(_:)` arrived.
    private var pendingInitialDeviceSnapshot: SyncStateSnapshot?
    /// Monotonic token incremented on `begin` and `end` to fence async `deviceSync` setup.
    private var deviceSyncSessionToken: UInt64 = 0
    /// Three-tier priority media scheduler (`P0` > `P1` > `P2`) owned by this host.
    private var mediaScheduler: PrimerMediaScheduler?
    /// Single-flight background StoreKit refresh task triggered when warm cache
    /// bypasses blocking `wait_reads`; cancelled on `end()`.
    private var backgroundStoreRefreshTask: Task<Void, Never>?
    private var backgroundStoreRefreshToken: UUID?
    private let launchStartPolicyClassifier: (@Sendable (PrimerPublication, NuxMachineSession) -> PrimerLaunchStartPolicy)?
    private let logger = Logger(subsystem: "io.nuxie.sdk", category: "PrimerHost")

    /// How long a record waits for its device's launch to hear whether its
    /// copy is current before it runs on what the phone knows.
    package static let launchAskWait: TimeInterval = 1

    private let askWait: TimeInterval

    /// A host whose pages are presented from what `presentingFrom` gives
    /// when a record starts: by default, the top view controller of the
    /// app's key window. A record waits `askWait` at most for its device's
    /// launch's ask; checks set it to tell how the ask settled.
    package init(
        presentingFrom: @escaping @MainActor () -> UIViewController? = { PrimerHost.topViewController() },
        askWait: TimeInterval = PrimerHost.launchAskWait,
        launchStartPolicy: (@Sendable (PrimerPublication, NuxMachineSession) -> PrimerLaunchStartPolicy)? = nil
    ) {
        self.presentingFrom = presentingFrom
        self.askWait = askWait
        self.launchStartPolicyClassifier = launchStartPolicy
    }

    // MARK: PrimerExperienceRunner

    nonisolated package var handlesSyncStateDirectly: Bool { true }

    package func begin(_ services: PrimerExperienceServices) async {
        guard self.services == nil else { return }
        self.services = services
        mediaScheduler = PrimerMediaScheduler()
        tracks = PrimerTracks(service: services.tracks, install: services.install)
        appHere = UIApplication.shared.applicationState != .background
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tellEach(.clock(PrimerClock(timeZone: .current))) }
        }
        if services.syncChannel != nil, let initial = services.initialSnapshot {
            activeDeviceInstallId = initial.installId ?? services.install
            applyDeviceState(initial)
        }
        list()
        settle()
        if let deviceSync = services.syncChannel {
            deviceSyncSessionToken &+= 1
            let token = deviceSyncSessionToken
            let providerOwner = UUID()
            deviceSyncProviderOwner = providerOwner
            let currentInstall = await deviceSync.installState()
            guard token == deviceSyncSessionToken, self.services != nil else { return }
            activeDeviceInstallId = currentInstall.installId
            await deviceSync.setHaveProvider({ [weak self] in
                await self?.collectHeldCopies() ?? HeldCopies(distinctIds: [], copies: [])
            }, owner: providerOwner)
            guard token == deviceSyncSessionToken, self.services != nil else {
                await deviceSync.setHaveProvider(nil, owner: providerOwner)
                return
            }
            let stream = await deviceSync.stateUpdates(replayCurrent: true)
            guard token == deviceSyncSessionToken, self.services != nil else {
                await deviceSync.setHaveProvider(nil, owner: providerOwner)
                return
            }
            deviceStateTask = Task { @MainActor [weak self] in
                for await snapshot in stream {
                    guard !Task.isCancelled, let self, self.deviceSyncSessionToken == token else { break }
                    self.applyDeviceState(snapshot)
                }
            }
        }
    }

    package func personIs(_ person: UInt64) {
        updatePerson(person, distinctId: nil)
    }

    package func personIs(_ person: UInt64, distinctId: String) {
        updatePerson(person, distinctId: distinctId)
    }

    private func updatePerson(_ person: UInt64, distinctId: String?) {
        let hadKnownIdentity = (here != nil && hereDistinctId != nil)
        let personChanged = (here != person)
        if !personChanged {
            if let distinctId, hereDistinctId != distinctId {
                if let previous = hereDistinctId {
                    hereAllowedDistinctIds = [previous, distinctId]
                } else {
                    hereAllowedDistinctIds = [distinctId]
                }
                hereDistinctId = distinctId
                if !hadKnownIdentity, let pending = pendingInitialDeviceSnapshot {
                    pendingInitialDeviceSnapshot = nil
                    applyDeviceState(pending)
                } else {
                    reconcileDeviceStateForCurrentPerson()
                }
            }
            return
        }
        if let distinctId {
            hereDistinctId = distinctId
            hereAllowedDistinctIds = [distinctId]
        } else {
            hereDistinctId = nil
            hereAllowedDistinctIds = []
        }
        here = person
        services?.productCache?.clearEntitlements()
        rounds.keepOnly(person)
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
        if !hadKnownIdentity, hereDistinctId != nil, let pending = pendingInitialDeviceSnapshot {
            pendingInitialDeviceSnapshot = nil
            applyDeviceState(pending)
        } else {
            pendingInitialDeviceSnapshot = nil
            reconcileDeviceStateForCurrentPerson()
        }
    }

    private func reconcileDeviceStateForCurrentPerson() {
        guard let deviceSync = services?.syncChannel,
              let person = here,
              hereDistinctId != nil else { return }
        let token = deviceSyncSessionToken
        Task { @MainActor [weak self] in
            let current = await deviceSync.currentState()
            guard let self,
                  self.deviceSyncSessionToken == token,
                  self.here == person else { return }
            self.applyDeviceState(current)
        }
    }

    package func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64,
                         admission: UInt64) async {
        // Sync-backed hosts drive listings exclusively from `syncChannel.stateUpdates`
        // in strict `stateSequence` order so out-of-band Core callbacks cannot overwrite
        // newer Sync state.
        if services?.syncChannel != nil { return }
        if here == nil { here = person }
        // A profile handed in before identity moved on to someone else.
        guard person == here, heard(admission) else { return }
        catalogIncomplete = false
        catalogProvisional = false
        retainedOmittedFiles.removeAll()
        if let files = services?.files {
            appliedInlineEpoch = files.currentInlineProtectionEpoch()
        }
        wanted = .listed(publications: publications, base: assetBase, person: person)
        list()
        settle()
    }

    package func withdraw(admission: UInt64, reason: PrimerWithdrawal) async {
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
            services?.productCache?.clearEntitlements()
            catalogIncomplete = false
            catalogProvisional = false
            retainedOmittedFiles.removeAll()
            wanted = .withdrawn
            endingAll = true
            rounds.dropAll()
        case .locale, .signedIn, .refused:
            // The same person: her records run on until they are over, and
            // what she kept stays.
            wanted = .held
        }
        list()
        settle()
    }

    package func presence(here: Bool) {
        guard appHere != here else { return }
        appHere = here
        // What profile requests brought or have in flight was for the launch or
        // return now over.
        if !here { rounds.leave() }
        for device in devices.values { device.presence(here: here) }
    }

    package func profileAsks(for person: UInt64) async -> PrimerProfileAsks? {
        guard here == nil || here == person else { return nil }
        let round = rounds.begin(for: person)
        let open = services == nil ? UIApplication.shared.applicationState != .background : appHere
        var copies: [PrimerProfileCopy] = []
        let hers = devices.filter { $0.key.person == person }
            .sorted { ($0.key.experience, $0.key.plan) < ($1.key.experience, $1.key.plan) }
        for (kept, device) in hers where !device.ended {
            guard let body = await device.askingWithCopy() else { continue }
            copies.append(PrimerProfileCopy(experienceId: kept.experience, planSha256: kept.plan, body: body))
        }
        return PrimerProfileAsks(round: round, person: person, open: open, copies: copies)
    }

    package func profileAnswered(_ answers: [PrimerProfileAnswer], to asks: PrimerProfileAsks) async {
        rounds.answered(here == nil || here == asks.person ? answers : [], to: asks)
    }

    package func offer(_ event: PrimerEvent) async {
        guard services != nil else { return }
        let values = event.values.sorted { $0.key < $1.key }.map { name, value in
            NuxMachineNamedValue(name: name, value: NuxMachineValue(value))
        }
        offers.append(Offer(name: event.name, at: event.at, values: values, person: event.person))
        settle()
    }

    package func dismiss() async {
        guard let presented = records.first(where: {
            !$0.closing && $0.presenter?.screenClaim.showing == true
        }) else {
            return
        }
        let device = presented.device
        let dismissedCopy = await device?.heldCopyForSync()
        if let presenter = presented.presenter {
            await presenter.dismissPresented()
            settle()
        }
        // If the Experience declined programmatic swipe/close (e.g. `swipe="none"`),
        // force-close its sheet and release only the exact copy we dismissed.
        if !presented.closing, presented.presenter?.status.record.isFinal != true {
            close(presented)
            settle()
            await presented.ending.wait()
            if let device, let dismissedCopy {
                await device.releaseDismissedCopy(matching: dismissedCopy)
            }
        } else {
            await presented.ending.wait()
        }
    }

    package func presentPreviewExperience(_ experienceId: String) async {
        let trimmed = experienceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingPreviewRequestToken &+= 1
        let requestToken = pendingPreviewRequestToken
        // Immediately invalidate any superseded target before awaiting sync state so an older
        // pending Experience cannot open or dismiss the current sheet while this request resolves.
        pendingPreviewExperienceId = nil

        if let deviceSync = services?.syncChannel {
            let sessionToken = deviceSyncSessionToken
            let latest = await deviceSync.currentState()
            guard services != nil, deviceSyncSessionToken == sessionToken else { return }
            applyDeviceState(latest)
        }

        guard pendingPreviewRequestToken == requestToken else { return }
        pendingPreviewExperienceId = trimmed
        await presentPendingPreviewExperienceIfReady()
    }

    private func readyPendingPreviewListing() -> (experience: Listed, person: UInt64)? {
        guard services != nil,
              let targetId = pendingPreviewExperienceId,
              case .listed(_, _, let person) = wanted,
              person == here,
              let experience = openListings.first(where: { $0.id == targetId }),
              experience.opened != nil else {
            return nil
        }
        return (experience, person)
    }

    private func hasBlockingRecordForPreview(targetId: String) -> Bool {
        records.contains {
            $0.presenter?.screenClaim.showing == true || $0.id == targetId
        }
    }

    private func tryQueueReadyPendingPreviewWithoutTeardown(callSettle: Bool) -> Bool {
        guard previewPresentationTask == nil,
              let ready = readyPendingPreviewListing(),
              let opened = ready.experience.opened,
              !hasBlockingRecordForPreview(targetId: ready.experience.id) else {
            return false
        }
        pendingPreviewExperienceId = nil
        let startEvent = opened.starts.sorted().first ?? "$preview_show"
        records.append(PrimerRecord(
            experience: ready.experience,
            person: ready.person,
            phase: .queued(.event(startEvent, values: []))
        ))
        if callSettle {
            settle()
        }
        return true
    }

    private func startPendingPreviewPresentationTask() -> Task<Void, Never> {
        previewPresentationTaskToken &+= 1
        let taskToken = previewPresentationTaskToken
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.runPendingPreviewPresentationLoop(taskToken: taskToken)
        }
        previewPresentationTask = task
        return task
    }

    private func schedulePendingPreviewPresentationIfReady() {
        guard previewPresentationTask == nil else { return }
        if tryQueueReadyPendingPreviewWithoutTeardown(callSettle: false) {
            return
        }
        guard readyPendingPreviewListing() != nil else { return }
        _ = startPendingPreviewPresentationTask()
    }

    private func presentPendingPreviewExperienceIfReady() async {
        if let existingTask = previewPresentationTask {
            await existingTask.value
        }
        guard services != nil, previewPresentationTask == nil else { return }
        if tryQueueReadyPendingPreviewWithoutTeardown(callSettle: true) {
            return
        }
        guard readyPendingPreviewListing() != nil else { return }
        let task = startPendingPreviewPresentationTask()
        await task.value
    }

    private func runPendingPreviewPresentationLoop(taskToken: UInt64) async {
        defer {
            if previewPresentationTaskToken == taskToken {
                previewPresentationTask = nil
            }
        }
        while !Task.isCancelled, services != nil {
            guard let ready = readyPendingPreviewListing() else { return }
            let targetId = ready.experience.id

            // Dismiss any currently showing Experience (or non-closing record for the same target)
            // and await full teardown before queuing the replacement so UIKit never tries to
            // present over a dismissing sheet and the current sheet stays visible while a new
            // Draft bundle is still downloading.
            if let blocking = records.first(where: {
                !$0.closing && ($0.presenter?.screenClaim.showing == true || $0.id == targetId)
            }) {
                if blocking.presenter?.screenClaim.showing == true {
                    let expectedRequestToken = pendingPreviewRequestToken
                    let expectedListing = ready.experience
                    let device = blocking.device
                    let dismissedCopy = await device?.heldCopyForSync()
                    guard !Task.isCancelled, services != nil else { return }
                    guard pendingPreviewRequestToken == expectedRequestToken,
                          let rechecked = readyPendingPreviewListing(),
                          rechecked.experience === expectedListing,
                          !blocking.closing,
                          blocking.presenter?.screenClaim.showing == true else {
                        continue
                    }
                    if let presenter = blocking.presenter {
                        await presenter.dismissPresented()
                        settle()
                    }
                    if !blocking.closing, blocking.presenter?.status.record.isFinal != true {
                        close(blocking)
                        settle()
                        await blocking.ending.wait()
                        if let device, let dismissedCopy {
                            await device.releaseDismissedCopy(matching: dismissedCopy, awaitPost: false)
                        }
                    } else {
                        await blocking.ending.wait()
                    }
                } else {
                    close(blocking)
                    settle()
                    await blocking.ending.wait()
                }
                continue
            }

            if let closingBlocking = records.first(where: {
                $0.closing && ($0.presenter?.screenClaim.showing == true || $0.id == targetId)
            }) {
                await closingBlocking.ending.wait()
                continue
            }

            guard let opened = ready.experience.opened else { return }
            pendingPreviewExperienceId = nil
            let startEvent = opened.starts.sorted().first ?? "$preview_show"
            records.append(PrimerRecord(
                experience: ready.experience,
                person: ready.person,
                phase: .queued(.event(startEvent, values: []))
            ))
            settle()
            return
        }
    }

    private func cancelPendingPreviewPresentation() {
        pendingPreviewExperienceId = nil
        pendingPreviewRequestToken &+= 1
        previewPresentationTaskToken &+= 1
        previewPresentationTask?.cancel()
        previewPresentationTask = nil
    }

    package func handleWebSurfaceReturn(_ webReturn: PrimerWebSurfaceReturn) async {
        let candidates = records.filter {
            !$0.closing
                && $0.person == webReturn.person
                && $0.presenter?.status.record.isFinal == false
        }

        let target: PrimerRecord?
        if let sessionId = webReturn.sessionId {
            // Explicit session IDs are strictly authoritative: `pendingWebSessionId` is registered
            // via `onSessionReady` before Safari opens, so a delayed return for an older session
            // can never steal or cancel a newly preparing or active session.
            target = candidates.first(where: { $0.pendingWebSessionId == sessionId })
        } else if webReturn.authoredExperienceId != nil || webReturn.experienceId != nil {
            // Sessionless claims (e.g. Web2App) only match a waiting record for the same Experience
            // that is not bound to an explicit App-to-Web session ID.
            target = candidates.first(where: { record in
                record.waitingForWebSurface
                    && record.pendingWebSessionId == nil
                    && ((webReturn.authoredExperienceId != nil && record.id == webReturn.authoredExperienceId)
                        || (webReturn.experienceId != nil && record.id == webReturn.experienceId))
            })
        } else {
            target = nil
        }

        guard let record = target, !record.closing else { return }
        record.openWebSurfaceTask?.cancel()
        record.openWebSurfaceTask = nil
        record.waitingForWebSurface = false
        record.pendingWebSessionId = nil

        guard let presenter = record.presenter else { return }
        if webReturn.cancelled || (webReturn.returnRoute?.isEmpty ?? true) {
            _ = await presenter.webSurfaceCancel()
        } else if let returnRoute = webReturn.returnRoute {
            let orderedParams = webReturn.returnParams.keys.sorted().compactMap {
                webReturn.returnParams[$0]
            }
            let stateJSON = WebJSONValue.encodeJSONObject(webReturn.persistedState)
            let machineMode: NuxMachineWebReturnMode = switch webReturn.returnMode {
            case .push: .push
            case .replace: .replace
            case .go: .go
            }
            let resumed = await presenter.webSurfaceResume(
                route: returnRoute,
                params: orderedParams,
                stateJSON: stateJSON,
                mode: machineMode
            )
            if !resumed, await presenter.isWaitingWebSurface() {
                _ = await presenter.webSurfaceCancel()
            }
        }
        settle()
    }

    package func end() async {
        guard let files = services?.files else { return }
        let deviceSync = services?.syncChannel
        let providerOwner = deviceSyncProviderOwner
        deviceSyncProviderOwner = nil
        deviceSyncSessionToken &+= 1
        deviceStateTask?.cancel()
        deviceStateTask = nil
        pendingInitialDeviceSnapshot = nil
        firstPresentedRecordId = nil
        if let deviceSync, let providerOwner {
            await deviceSync.setHaveProvider(nil, owner: providerOwner)
        }
        // Every record ends at once and every listing goes: each is kept,
        // closing, until everything it started is done.
        endingAll = true
        settle()
        endDevices { _ in true }
        for listing in openListings {
            listing.closing = true
            listing.fetching.forEach { $0.cancel() }
        }
        wanted = .unheard
        here = nil
        hereDistinctId = nil
        hereAllowedDistinctIds = []
        activeDeviceInstallId = nil
        cancelPendingPreviewPresentation()
        lastAppliedStateSequence = 0
        appliedInlineEpoch = 0
        verifiedCatalogCache = nil
        catalogIncomplete = false
        catalogProvisional = false
        retainedOmittedFiles.removeAll()
        wipeDisksWithoutPreservingTracks = false
        admission = 0
        offers = []
        refusals = [:]
        rounds.dropAll()
        monitor?.cancel()
        monitor = nil
        online = nil
        if let timeZoneObserver { NotificationCenter.default.removeObserver(timeZoneObserver) }
        timeZoneObserver = nil
        let scheduler = mediaScheduler
        mediaScheduler = nil
        backgroundStoreRefreshTask?.cancel()
        backgroundStoreRefreshTask = nil
        backgroundStoreRefreshToken = nil
        services = nil
        await scheduler?.cancelAll()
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
            over.forEach { $0.device?.recordOver(of: $0.presenter) }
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
            cancelPendingPreviewPresentation()
            for record in records where !record.closing { close(record) }
            endDevices { _ in true }
            keepStored(services)
            settleAgain = true
        }
        // A record of anyone but the person on the device ends at once, as
        // after a kill, and her disk goes with the prune.
        if let here {
            let departing = records.filter { !$0.closing && $0.person != here }
            if !departing.isEmpty || devices.keys.contains(where: { $0.person != here }) {
                for record in departing { close(record) }
                endDevices { $0.person != here }
                keepStored(services)
                settleAgain = true
            }
        }
        // queued: each offered event committed for the person whose
        // profile is listed, while she is the person on the device, queues
        // a record for her of every open Experience whose client starts on
        // it, in the profile's order, unless that Experience has a record
        // already. An event of anyone else queues nothing. A record begun
        // from a copy that has not opened (a copy of none starts nothing)
        // does not take the event: it is kept, for that Experience only,
        // until that record is over or open.
        var waiting: [Offer] = []
        if case .listed(_, _, let person) = wanted, person == here {
            for offer in offers where offer.person == person {
                for experience in openListings where offer.experience == nil || offer.experience == experience.id {
                    guard let opened = experience.opened, offer.at >= opened.at,
                          opened.starts.contains(offer.name) else { continue }
                    if let running = records.first(where: { !$0.closing && $0.id == experience.id }) {
                        if running.copyNotOpen {
                            var kept = offer
                            kept.experience = experience.id
                            waiting.append(kept)
                        }
                        continue
                    }
                    records.append(PrimerRecord(experience: experience, person: person,
                                             phase: .queued(.event(offer.name, values: offer.values))))
                }
            }
        }
        offers = waiting
        openDevices(services)
        if pendingPreviewExperienceId != nil {
            schedulePendingPreviewPresentationIfReady()
        }
        // starting to started: its session answered the start, or the
        // start returned without one.
        for record in records where !record.closing {
            guard case .starting = record.phase, let presenter = record.presenter else { continue }
            if case .notStarted = presenter.status.record, !record.startReturned { continue }
            record.phase = .started
        }
        // queued to starting: one at a time, in the order queued, once its
        // device's launch has asked the server and heard back, failed, or
        // waited `launchAskWait` (an event that comes while the launch's ask
        // is out waits for it to settle). A record
        // whose Experience has no device for her is let go.
        let open = records.filter { !$0.closing }
        if !open.contains(where: { if case .starting = $0.phase { true } else { false } }),
           let next = nextReadyQueuedRecord(in: open, services: services) {
            if !start(next, services: services) {
                if next.fromCopy {
                    devices[next.kept]?.clearLastOfferedCopy()
                }
                close(next)
                settleAgain = true
            }
        }
        giveTheScreen()
        watchConnection()
    }

    private func launchStartPolicy(
        for experience: Listed,
        beginning: NuxMachineBeginning
    ) -> PrimerLaunchStartPolicy {
        if case .event(let name, _) = beginning,
           let eventPolicy = experience.opened?.eventStartPolicies[name] {
            return eventPolicy
        }
        return experience.launchStartPolicy
    }

    private func launchStartPolicy(for record: PrimerRecord) -> PrimerLaunchStartPolicy {
        if case .queued(let beginning) = record.phase {
            return launchStartPolicy(for: record.experience, beginning: beginning)
        }
        return record.experience.launchStartPolicy
    }

    /// Selects the next queued record to start while strictly preserving
    /// profile FIFO ordering among equally gated experiences (so network
    /// completion order never lets a lower-priority listed experience overtake
    /// an earlier one on the same event). Only `.clientReady` or `.fromCopy`
    /// records may bypass a head queued record that is waiting on sync.
    private func nextReadyQueuedRecord(
        in open: [PrimerRecord],
        services: PrimerExperienceServices
    ) -> PrimerRecord? {
        let queued = open.filter { if case .queued = $0.phase { true } else { false } }
        guard let head = queued.first else { return nil }
        if canStartQueuedRecord(head, services: services) {
            return head
        }
        if !head.recordedBlockingSyncWait {
            head.recordedBlockingSyncWait = true
            services.startupMetrics?.recordBlockingSyncWait()
        }
        guard services.syncChannel != nil else { return nil }
        return queued.dropFirst().first { record in
            (record.fromCopy || launchStartPolicy(for: record) == .clientReady)
                && canStartQueuedRecord(record, services: services)
        }
    }

    private func canStartQueuedRecord(
        _ record: PrimerRecord,
        services: PrimerExperienceServices
    ) -> Bool {
        guard let device = devices[record.kept] else { return true }
        if record.fromCopy {
            return true
        }
        guard services.syncChannel != nil else {
            // Legacy PrimerTransport preserves Q2 launchAskWait fallback behavior.
            return device.asked
        }
        switch launchStartPolicy(for: record) {
        case .clientReady:
            return true
        case .defaultLaunchWait:
            return device.asked
        case .serverGated:
            return device.hasLiveAnswer
        }
    }

    /// End `record` at once, as after a kill: its session is let go with
    /// nothing reported, its disk with it, and its page goes. It is kept,
    /// closing, until everything it started is done.
    private func close(_ record: PrimerRecord) {
        record.closing = true
        record.openWebSurfaceTask?.cancel()
        record.openWebSurfaceTask = nil
        record.waitingForWebSurface = false
        record.pendingWebSessionId = nil
        record.presenter?.end()
        // Its edge gives the session back once it has closed, before a
        // record after it opens another.
        record.device?.recordOver(of: record.presenter)
    }

    // MARK: Devices

    /// Open a device for each Experience open for the person whose profile
    /// is listed, while she is the person on the device, and walk its
    /// launch; let go of each device whose Experience is no longer listed
    /// once no record runs on it.
    private func openDevices(_ services: PrimerExperienceServices) {
        guard case .listed(_, _, let person) = wanted, person == here else { return }
        var wantedKeys = Set<PrimerDisk.Kept>()
        for experience in openListings {
            guard let opened = experience.opened else { continue }
            let kept = PrimerDisk.Kept(person: person, experience: experience.id,
                                    plan: experience.publication.plan.sha256)
            wantedKeys.insert(kept)
            guard devices[kept] == nil else { continue }
            let refusal = refusals[person] ?? PrimerRefusal()
            refusals[person] = refusal
            do {
                let device = try PrimerDevice(
                    kept: kept, planHandle: opened.planHandle, transport: services.transport,
                    syncChannel: services.syncChannel,
                    deviceInstallId: activeDeviceInstallId,
                    allowedDeviceDistinctIds: { [weak self] in
                        self?.allowedDeviceDistinctIds(for: kept.person) ?? []
                    },
                    disk: disk(services), tracks: tracks, refusal: refusal, askWait: askWait,
                    appHere: { [weak self] in self?.appHere ?? false },
                    worldNow: { [weak self] in
                        guard let self else { return (online: true, clear: true) }
                        return (online: self.currentlyOnline,
                                clear: !self.records.contains { $0.presenter?.screenClaim.showing == true })
                    },
                    rounds: rounds)
                device.onAsked = { [weak self] in self?.settle() }
                device.onCopy = { [weak self, weak device] copy, identity in
                    guard let self, let device else { return false }
                    return self.copyArrived(copy, identity: identity, for: device)
                }
                device.onLetGo = { [weak self, weak device] in
                    guard let self, let device else { return }
                    self.letGo(device)
                }
                devices[kept] = device
                device.launch()
                logger.info("nux.device \(experience.id, privacy: .public) opened")
            } catch {
                logger.error("""
                    nux.device \(experience.id, privacy: .public) not opened: \(String(describing: error), privacy: .public)
                    """)
            }
        }
        // A device let go here was still named when the disks were last
        // kept: keep them again, so its disk goes with it.
        if endDevices({ kept in
            !wantedKeys.contains(kept) && !records.contains { !$0.closing && $0.kept == kept }
        }) {
            keepStored(services)
        }
    }

    /// Let go of each device `which` names: nothing more is said or written
    /// for it. True when any was let go.
    @discardableResult
    private func endDevices(_ which: (PrimerDisk.Kept) -> Bool) -> Bool {
        var any = false
        for (kept, device) in devices where which(kept) {
            device.end()
            devices[kept] = nil
            any = true
        }
        return any
    }

    /// The server gave `device`, which held no copy, the copy `copy`: queue a
    /// record of its Experience on it, unless the Experience has one or no window
    /// can present it. Returns `true` when accepted into the host.
    private func copyArrived(
        _ copy: Data,
        identity: (id: UInt64, generation: UInt32)?,
        for device: PrimerDevice
    ) -> Bool {
        guard devices[device.kept] === device,
              let experience = openListings.first(where: {
                  $0.id == device.kept.experience && $0.publication.plan.sha256 == device.kept.plan
              }),
              !records.contains(where: { !$0.closing && $0.id == experience.id }),
              presentingFrom() != nil else {
            logger.info("nux.copy \(device.kept.experience, privacy: .public) not begun: a record runs, it is not listed, or no window")
            return false
        }
        let record = PrimerRecord(
            experience: experience,
            person: device.kept.person,
            phase: .queued(.copy(copy)),
            offeredCopyIdentity: identity
        )
        records.append(record)
        settle()
        return !record.closing
    }

    /// The copy the record on `device` ran on was let go: the server heard
    /// its ending, or said it is not current. The record ends at once; the
    /// device runs on.
    private func letGo(_ device: PrimerDevice) {
        for record in records where record.device === device && !record.closing {
            guard case .started = record.phase, record.presenter?.status.record.isFinal == false else { continue }
            logger.info("nux.record \(record.id, privacy: .public) let go: the server has its copy")
            close(record)
        }
        settle()
    }

    /// Whether `record` is over: everything it started is done (its start
    /// has returned, its page is down, and no file its page asked for is
    /// still being fetched), and it has ended: it was ended at once, its
    /// session has ended, or, still queued, its publication is no longer
    /// listed.
    private func isOver(_ record: PrimerRecord) -> Bool {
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
    /// top now and kept from opening a page until it has the screen, on its
    /// device's session, lent to the record's edge once the edge of any
    /// record before it has closed. False when there is no window to present
    /// from, or no device.
    private func start(_ record: PrimerRecord, services: PrimerExperienceServices) -> Bool {
        guard case .queued(let beginning) = record.phase, let opened = record.experience.opened,
              let device = devices[record.kept] else {
            return false
        }
        if let offered = record.offeredCopyIdentity,
           !device.isQueuedCopyStillCurrent(id: offered.id, generation: offered.generation) {
            logger.info("nux.start \(record.id, privacy: .public): dropping obsolete queued server copy")
            return false
        }
        guard let host = presentingFrom() else {
            logger.error("nux.start \(record.id, privacy: .public) on \(beginning.said, privacy: .public): no window")
            return false
        }
        let presenter = NuxMachineSheetPresenter(host: host) { [weak self] _ in self?.settle() }
        presenter.onScreenClaim = { [weak self] _ in self?.settle() }
        presenter.onIslandUnplaced = { [weak self, weak record] event in
            guard let self, let record else { return }
            self.islandUnplaced(event, in: record)
        }
        presenter.onOpenWebSurface = { [weak self, weak record] surface in
            guard let self, let record else { return }
            self.openWebSurface(surface, in: record)
        }
        if let startupMetrics = services.startupMetrics {
            presenter.onFirstScreenOpened = { [weak self, weak record, weak startupMetrics] in
                guard let self, let record, let startupMetrics else { return }
                if self.firstPresentedRecordId == nil {
                    self.firstPresentedRecordId = record.instanceId
                    startupMetrics.recordScreen1Opened()
                    if let completedAt = record.screen1MediaCompletedUptimeNanos {
                        startupMetrics.recordScreen1MediaComplete(atUptimeNanos: completedAt)
                    }
                }
            }
            presenter.onFirstVblankPainted = { [weak startupMetrics] presentedUptimeNanos in
                startupMetrics?.recordFirstVblankPainted(atUptimeNanos: presentedUptimeNanos)
            }
            presenter.onLoadingShimmerShown = { [weak startupMetrics] in
                startupMetrics?.recordShimmerShown()
            }
        }
        let recordPolicy = launchStartPolicy(for: record.experience, beginning: beginning)
        presenter.blocked = true
        record.presenter = presenter
        record.device = device
        record.phase = .starting
        recordsStarted += 1
        let store = PrimerStore(service: services.store, person: record.person,
                             publication: record.experience.publication,
                             sleepProvider: services.sleepProvider,
                             cache: services.productCache)
        let prewarmStore = services.store
        let prewarmCache = services.productCache
        let prepareClientReads: (@Sendable ([UInt32]) async -> Void)? = prewarmCache.map { cache in
            { @Sendable [weak self] _ in
                let epoch = cache.currentEpoch()
                let ids = cache.cachedProductIDs()
                guard !ids.isEmpty else { return }
                let refresh: @Sendable () async -> Void = {
                    await withTaskGroup(of: Void.self) { group in
                        for id in ids {
                            group.addTask {
                                guard !Task.isCancelled else { return }
                                let entitlementRev = cache.entitlementRevision(for: id)
                                if let live = try? await prewarmStore.product(id: id), !Task.isCancelled {
                                    cache.store(
                                        product: live,
                                        expectedEpoch: epoch,
                                        expectedEntitlementRevision: entitlementRev
                                    )
                                }
                            }
                        }
                    }
                }
                // When both cached StoreKit products AND their ownership/entitlement
                // entries are already warm (not cleared by `clearEntitlements()`),
                // hydrate immediately with zero blocking hold and refresh StoreKit 2
                // asynchronously in the background. After `clearEntitlements()`,
                // conservatively wait for live ownership hydration.
                if cache.hasCompleteWarmSnapshot() {
                    Task { @MainActor [weak self] in
                        self?.scheduleBackgroundStoreRefresh(refresh)
                    }
                    return
                }
                await refresh()
            }
        }
        let sleepProvider = services.sleepProvider
        let edgeSleep: @Sendable (TimeInterval) async throws -> Void = { duration in
            try await sleepProvider.sleep(for: duration)
        }
        let openLink = services.openLink
        let hapticsEnabled = services.hapticsEnabled
        let hapticAdapter = services.hapticAdapter
        let trustsNativeShaders = record.experience.publication.hasVerifiedEd25519Signature
        let mediaCompleteCallback: (@Sendable () -> Void)? = services.startupMetrics.map { metrics in
            { @Sendable [weak self, weak record] in
                let completedAt = DispatchTime.now().uptimeNanoseconds
                Task { @MainActor [weak self, weak record] in
                    guard let self, let record else { return }
                    if record.screen1MediaCompletedUptimeNanos == nil {
                        record.screen1MediaCompletedUptimeNanos = completedAt
                    }
                    if self.firstPresentedRecordId == record.instanceId {
                        metrics.recordScreen1MediaComplete(atUptimeNanos: completedAt)
                    }
                }
            }
        }
        // The record owns each file its page asks for until that ask is
        // over: it is not over before then.
        let bytes = PrimerByteSource(
            publication: record.experience.publication,
            base: record.experience.base,
            files: services.files,
            scheduler: mediaScheduler
        ) { [weak self, weak record] asking in
            guard let record else { return }
            record.downloads += asking ? 1 : -1
            if record.downloads == 0 { self?.settle() }
        }
        let requiresLiveAnswerAfterHandoff = services.syncChannel != nil
            && !record.fromCopy
            && recordPolicy == .serverGated
        record.start = Task { [weak self] in
            // The session is the device's: an edge of a record before this
            // one gives it back as it closes, and the device tells it what
            // is true now, so the record runs on what the phone knows. From
            // then on, where she is reaches this presenter too, so it starts
            // knowing what the session was told.
            await device.free(for: presenter)
            if requiresLiveAnswerAfterHandoff, !device.hasLiveAnswer {
                self?.logger.info("nux.start \(record.id, privacy: .public): session renewed during handoff without live answer; deferring server-gated start")
                presenter.end()
                device.recordOver(of: presenter)
                record.presenter = nil
                record.device = nil
                record.start = nil
                record.startReturned = false
                record.phase = .queued(beginning)
                if let self, self.recordsStarted > 0 {
                    self.recordsStarted -= 1
                }
                self?.settle()
                return
            }
            if let offered = record.offeredCopyIdentity,
               !device.isQueuedCopyStillCurrent(id: offered.id, generation: offered.generation) {
                self?.logger.info("nux.start \(record.id, privacy: .public): dropping obsolete server copy after device handoff")
                presenter.end()
                record.startReturned = true
                self?.settle()
                return
            }
            let admissionGate = PrimerAdmissionGate(device: device, generation: device.currentLiveAnswerGeneration)
            let canStartCheck: (@Sendable () async -> Bool)?
            if requiresLiveAnswerAfterHandoff {
                canStartCheck = { @Sendable () async -> Bool in
                    await admissionGate.revalidate()
                }
            } else {
                canStartCheck = nil
            }
            await presenter.start(beginning) { onReport in
                let edge = device.lend(to: presenter) { session in
                    NuxMachineEdge(
                        session: session,
                        store: store,
                        bytes: bytes,
                        keepDisk: device.keepDisk(),
                        tracked: device.tracked(),
                        serverCall: device.postServerCall(),
                        openLink: openLink,
                        prepareClientReads: prepareClientReads,
                        canStart: canStartCheck,
                        engineStepDeadline: NuxMachineEdge.defaultEngineStepDeadline,
                        sleep: edgeSleep,
                        hapticActuator: NuxHapticActuatorFactory.make(
                            hapticsEnabled: hapticsEnabled,
                            adapter: hapticAdapter
                        ),
                        // Native Metal shaders are trusted only when the publication's
                        // manifest bytes passed strict Ed25519 verification against
                        // pinned trust roots before JSON parsing (`shaderBytes(for:)`
                        // additionally enforces kind, media type, byte size, and SHA-256).
                        trustsNativeShaders: trustsNativeShaders,
                        allowPlaceholderImages: true,
                        onScreen1MediaComplete: mediaCompleteCallback,
                        onReport: onReport
                    )
                }
                return (edge, try opened.planHandle.openSession())
            }
            if admissionGate.isDeferred {
                presenter.end()
                device.recordOver(of: presenter)
                if !record.closing {
                    self?.logger.info("nux.start \(record.id, privacy: .public): server admission invalidated before session.start; deferring server-gated start")
                    record.presenter = nil
                    record.device = nil
                    record.start = nil
                    record.startReturned = false
                    record.phase = .queued(beginning)
                    if let self, self.recordsStarted > 0 {
                        self.recordsStarted -= 1
                    }
                } else {
                    record.startReturned = true
                }
                self?.settle()
                return
            }
            self?.recordsExecuted += 1
            record.startReturned = true
            self?.settle()
        }
        return true
    }

    private func scheduleBackgroundStoreRefresh(_ refresh: @escaping @Sendable () async -> Void) {
        guard let sleepProvider = services?.sleepProvider, backgroundStoreRefreshTask == nil else { return }
        let token = UUID()
        backgroundStoreRefreshToken = token
        backgroundStoreRefreshTask = Task(priority: .utility) { [weak self] in
            await NuxieCore.runBoundedCancellable(timeout: 5.0, sleepProvider: sleepProvider) {
                await refresh()
            }
            await MainActor.run {
                guard let self, self.backgroundStoreRefreshToken == token else { return }
                self.backgroundStoreRefreshTask = nil
                self.backgroundStoreRefreshToken = nil
            }
        }
    }

    /// Capture a non-fatal `island.unplaced` Experience event once per
    /// `(showing, island)`, ending and dismissing nothing. Carries only
    /// presentation and scene-object identifiers — never field text.
    private func islandUnplaced(_ event: NuxMachineUnplacedIsland, in record: PrimerRecord) {
        guard !record.closing, let tracks else { return }
        guard record.unplacedIslands.insert(event).inserted else { return }
        let track = PrimerTrack(
            name: "island.unplaced",
            properties: Self.unplacedIslandProperties(event),
            experienceId: record.id,
            eventId: UUID(),
            at: Date(),
            person: record.person
        )
        tracks.capture(track)
    }

    private func openWebSurface(_ surface: NuxMachineOpenWebSurface, in record: PrimerRecord) {
        guard !record.closing else { return }
        guard let webSurface = services?.webSurface else {
            logger.warning("nux.web_surface \(record.id, privacy: .public): webSurface service unavailable; cancelling web handoff")
            Task { @MainActor [weak self, weak record] in
                guard let record, !record.closing else { return }
                _ = await record.presenter?.webSurfaceCancel()
                self?.settle()
            }
            return
        }

        let publication = record.experience.publication
        let persistedState = Self.encodePersistedState(surface.persistedState)
        let request = WebSessionRequest(
            experienceId: publication.experienceId,
            experienceVersionId: publication.experienceVersionId,
            targetRoute: surface.route,
            targetParams: surface.params.isEmpty ? nil : surface.params,
            targetQuery: surface.query,
            persistedState: persistedState.isEmpty ? nil : persistedState,
            locale: Self.bcp47LocaleIdentifier(for: Locale.current)
        )

        record.openWebSurfaceTask?.cancel()
        record.waitingForWebSurface = true
        record.pendingWebSessionId = nil
        let person = record.person

        record.openWebSurfaceTask = Task { @MainActor [weak self, weak record] in
            do {
                let session = try await webSurface.openWebSurfaceSession(
                    request,
                    expectedPersonGeneration: person,
                    onSessionReady: { sessionId in
                        await MainActor.run {
                            guard let record, !record.closing, record.waitingForWebSurface else {
                                return
                            }
                            record.pendingWebSessionId = sessionId
                        }
                    }
                )
                guard !Task.isCancelled, let record, !record.closing, record.waitingForWebSurface else {
                    return
                }
                record.pendingWebSessionId = session.sessionId
            } catch is CancellationError {
                guard let record, !record.closing, record.waitingForWebSurface else { return }
                record.waitingForWebSurface = false
                record.pendingWebSessionId = nil
                _ = await record.presenter?.webSurfaceCancel()
                self?.settle()
            } catch {
                self?.logger.warning("nux.web_surface \(publication.experienceId, privacy: .public) open failed: \(error.localizedDescription, privacy: .public)")
                guard let record, !record.closing, record.waitingForWebSurface else { return }
                record.waitingForWebSurface = false
                record.pendingWebSessionId = nil
                _ = await record.presenter?.webSurfaceCancel()
                self?.settle()
            }
        }
    }

    private static func encodePersistedState(_ fields: [NuxMachineField]) -> [String: WebJSONValue] {
        var result: [String: WebJSONValue] = [:]
        result.reserveCapacity(fields.count)
        for field in fields where !field.name.isEmpty {
            if let encoded = encodeArgumentValue(field.value) {
                result[field.name] = encoded
            }
        }
        return result
    }

    private static func encodeArgumentValue(_ value: NuxMachineArgumentValue) -> WebJSONValue? {
        switch value {
        case .bool(let flag):
            return .bool(flag)
        case .number(let number):
            guard number.isFinite else { return nil }
            let rounded = number.rounded(.towardZero)
            if rounded == number,
               number >= -9_007_199_254_740_992,
               number <= 9_007_199_254_740_992 {
                let intValue = Int(number)
                if Double(intValue) == number {
                    return .int(intValue)
                }
            }
            return .double(number)
        case .text(let text), .enumeration(let text):
            return .string(text)
        case .nothing:
            return .null
        case .duration(let ms), .moment(let ms):
            return .int(Int(clamping: ms))
        case .shape(let children):
            var dict: [String: WebJSONValue] = [:]
            dict.reserveCapacity(children.count)
            for child in children where !child.name.isEmpty {
                if let encoded = encodeArgumentValue(child.value) {
                    dict[child.name] = encoded
                }
            }
            return .object(dict)
        case .list(let elements):
            return .array(elements.compactMap(encodeArgumentValue))
        }
    }

    private static func bcp47LocaleIdentifier(for locale: Locale) -> String {
        let base = locale.identifier
            .split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? locale.identifier
        return base.replacingOccurrences(of: "_", with: "-")
    }

    /// JSON properties for `island.unplaced`: presentation and scene-object
    /// path identifiers only, never field text.
    package static func unplacedIslandProperties(_ event: NuxMachineUnplacedIsland) -> String {
        let object: [String: Any] = [
            "instance": event.shown.instance,
            "island": event.path,
            "journey": event.shown.journey,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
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
        // A device with no record on it: the screen is clear while no
        // record's page shows.
        let showing = records.contains { $0.presenter?.screenClaim.showing == true }
        for device in devices.values { device.world(.clear(!showing)) }
    }

    /// The records in the profile's order, a leaving record after every
    /// listed one, and in the order queued among equals.
    private func inProfileOrder() -> [PrimerRecord] {
        let listings = openListings
        let rank = { (record: PrimerRecord) in listings.firstIndex { $0 === record.experience } ?? listings.count }
        return records.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Whether the screen is clear for `record`: no other record's page is
    /// showing, a closing record's included.
    private func clear(for record: PrimerRecord) -> Bool {
        !records.contains { $0 !== record && $0.presenter?.screenClaim.showing == true }
    }

    /// Tell every record's presenter `word`. A closing record hears nothing.
    private func tellEach(_ word: NuxMachineWorldWord) {
        for record in records where !record.closing { record.presenter?.world(word) }
        for device in devices.values { device.world(word) }
    }

    // MARK: Files

    /// List what the profile channel wants: keep each listed publication
    /// that is the same under the same base, fetching its plan and views
    /// again if they could not be fetched; fetch the rest; and close what
    /// is no longer listed: its fetches are stopped, and it is kept until
    /// each has ended.
    /// Bounds synchronous cached-plan disk reads + SHA-256 verification on
    /// `@MainActor` during a single `list()` pass so large warm catalogs never
    /// stall Frame 0. Plans beyond the budget load via the async verified path.
    private struct SyncPlanReadBudget {
        static let maxPlans = 8
        static let maxTotalBytes = 2 * 1_024 * 1_024
        static let maxSinglePlanBytes = 512 * 1_024

        var remainingPlans: Int = maxPlans
        var remainingBytes: Int = maxTotalBytes

        mutating func tryReserve(bytes: Int) -> Bool {
            guard bytes >= 0,
                  bytes <= Self.maxSinglePlanBytes,
                  remainingPlans > 0,
                  bytes <= remainingBytes else {
                return false
            }
            remainingPlans -= 1
            remainingBytes -= bytes
            return true
        }
    }

    private func list() {
        guard let services else { return }
        var syncPlanBudget = SyncPlanReadBudget()
        var next: [Listed] = []
        if case .listed(let publications, let base, _) = wanted {
            for publication in publications where !next.contains(where: { $0.id == publication.experienceId }) {
                if let kept = openListings.first(where: { $0.publication == publication && $0.base == base }) {
                    if kept.unfetched {
                        refetch(kept, services: services, settleAfterSyncOpen: false, syncPlanBudget: &syncPlanBudget)
                    }
                    next.append(kept)
                } else {
                    let experience = Listed(publication: publication, base: base)
                    fetch(experience, services: services, settleAfterSyncOpen: false, syncPlanBudget: &syncPlanBudget)
                    next.append(experience)
                }
            }
        }
        let verifiedIds = Set(next.map(\.id))
        for gone in openListings where !next.contains(where: { $0 === gone }) {
            if (catalogIncomplete || catalogProvisional), !verifiedIds.contains(gone.id) {
                var hashes = Set<String>([gone.publication.plan.sha256])
                gone.publication.assets.forEach { hashes.insert($0.sha256) }
                retainedOmittedFiles[gone.id] = hashes
            }
            gone.closing = true
            gone.fetching.forEach { $0.cancel() }
        }
        for experience in next {
            retainedOmittedFiles.removeValue(forKey: experience.id)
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
    private func keepStored(_ services: PrimerExperienceServices) {
        let disk = disk(services)
        switch wanted {
        case .unheard, .held:
            if let here { disk.keep(person: here) }
            return
        case .withdrawn, .listed: break
        }
        // The listed person's disk of each listed publication, and each
        // device's own: another person's goes.
        var disks = Array(devices.keys)
        if case .listed(_, _, let person) = wanted {
            disks += openListings.map {
                PrimerDisk.Kept(person: person, experience: $0.id, plan: $0.publication.plan.sha256)
            }
        }
        var stored = Set<String>()
        if case .listed(_, _, let person) = wanted, (catalogIncomplete || catalogProvisional) {
            // Partial or provisional catalog: protect session disks that may belong
            // to omitted or newer unconfirmed versions, protect pre-existing cached
            // files via `namePartial` baseline, and preserve last verified asset
            // hashes for experiences omitted by partial updates.
            if !catalogProvisional {
                let verifiedExperienceIds = Set(openListings.map(\.id))
                for left in disk.leaving(disks, person: person) {
                    if !verifiedExperienceIds.contains(left.about.experience)
                        || (!wipeDisksWithoutPreservingTracks
                            && holdsUncapturedTracks(left, person: person, services: services)) {
                        disks.append(left.kept)
                        stored.insert(left.about.plan)
                    }
                }
            } else {
                for left in disk.leaving(disks, person: person) {
                    stored.insert(left.about.plan)
                }
            }
            for hashes in retainedOmittedFiles.values {
                stored.formUnion(hashes)
            }
            let named = listed + records.map(\.experience)
            for experience in named {
                stored.insert(experience.publication.plan.sha256)
                experience.publication.assets.forEach { stored.insert($0.sha256) }
            }
            kept.namePartial(stored)
            let files = services.files
            let kept = kept
            let inlineEpoch = appliedInlineEpoch
            let before = pruning
            pruning = Task {
                await before?.value
                await files.keep(kept, inlineEpoch: inlineEpoch)
            }
            if catalogProvisional {
                disk.keep(person: person)
            } else {
                disk.keep(disks)
            }
            return
        }
        retainedOmittedFiles.removeAll()
        // A disk of hers that would go while it holds a track not yet
        // captured stays, with its plan, until each is captured—
        // except when wiping for a `410 Gone` tombstone or install reset.
        if let here, !wipeDisksWithoutPreservingTracks {
            for left in disk.leaving(disks, person: here)
            where holdsUncapturedTracks(left, person: here, services: services) {
                disks.append(left.kept)
                stored.insert(left.about.plan)
            }
        }
        let named = listed + records.map(\.experience)
        for experience in named {
            stored.insert(experience.publication.plan.sha256)
            experience.publication.assets.forEach { stored.insert($0.sha256) }
        }
        kept.name(stored)
        let files = services.files
        let kept = kept
        let inlineEpoch = appliedInlineEpoch
        let before = pruning
        pruning = Task {
            await before?.value
            await files.keep(kept, inlineEpoch: inlineEpoch)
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
    private func holdsUncapturedTracks(_ left: PrimerDisk.Leaving, person: UInt64,
                                       services: PrimerExperienceServices) -> Bool {
        guard let tracks else { return false }
        let experience = left.about.experience
        do {
            guard let plan = services.files.stored(left.about.plan) else {
                logger.error("nux.tracks \(experience, privacy: .public): its plan is gone with its disk")
                return false
            }
            let session = try NuxMachineSession(plan: plan)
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

    /// Fetch the plan of `experience`, then open it; and fetch
    /// each of its pictures and fonts in the background as it is listed.
    /// Each fetch is the listing's until it ends.
    private func fetch(
        _ experience: Listed,
        services: PrimerExperienceServices,
        settleAfterSyncOpen: Bool = true,
        syncPlanBudget: inout SyncPlanReadBudget
    ) {
        let publication = experience.publication
        let base = experience.base
        let files = services.files
        let scheduler = mediaScheduler
        let cachedPlan: Data?
        if files.hasStoredFileSync(sha256: publication.plan.sha256),
           syncPlanBudget.tryReserve(bytes: publication.plan.sizeBytes) {
            cachedPlan = files.storedVerifiedSync(
                sha256: publication.plan.sha256,
                expectedSize: publication.plan.sizeBytes
            )
        } else {
            cachedPlan = nil
        }
        if let cachedPlan {
            open(experience, plan: cachedPlan, settleAfter: settleAfterSyncOpen)
        } else {
            experience.running += 1
            let planMeta = publication.plan
            let experienceId = publication.experienceId
            experience.fetching.append(Task { [weak self, weak experience] in
                defer { self?.fetchEnded(experience) }
                do {
                    // Run download/ensure and verified disk read off `@MainActor`
                    // at `P0` (.critical) so plans preempt background media prefetches
                    // and never stall the UI thread.
                    let work = Task.detached(priority: .userInitiated) { () async throws -> Data in
                        let planFile: URL
                        if let scheduler {
                            planFile = try await scheduler.run(key: planMeta.sha256, priority: .critical) {
                                try await files.ensure(
                                    key: planMeta.key,
                                    sha256: planMeta.sha256,
                                    sizeBytes: planMeta.sizeBytes,
                                    base: base
                                )
                            }
                        } else {
                            planFile = try await files.ensure(
                                key: planMeta.key,
                                sha256: planMeta.sha256,
                                sizeBytes: planMeta.sizeBytes,
                                base: base
                            )
                        }
                        try Task.checkCancellation()
                        let read = try BoundedFileIO.read(at: planFile, maximumBytes: planMeta.sizeBytes)
                        guard read.digest.byteCount == planMeta.sizeBytes,
                              read.digest.sha256 == planMeta.sha256 else {
                            await files.invalidateIfCorrupt(
                                sha256: planMeta.sha256,
                                maximumBytes: max(64 * 1_024 * 1_024, planMeta.sizeBytes)
                            )
                            throw BoundedFileVerificationError.sha256Mismatch(
                                expected: planMeta.sha256,
                                actual: read.digest.sha256
                            )
                        }
                        return read.data
                    }
                    let planBytes = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    guard !Task.isCancelled, let self, let experience else { return }
                    self.open(experience, plan: planBytes)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.logger.error("""
                        nux.files \(experienceId, privacy: .public): plan not on the device: \
                        \(String(describing: error), privacy: .public)
                        """)
                    experience?.unfetched = true
                    self?.watchConnection()
                }
            })
        }
        // Schedule background catalog assets at `P2` (.prefetch, max 2, strictly
        // paused while any `P0` plan/structural or `P1` visible Screen-1 media
        // fetch is queued or active) instead of unbounded parallel downloads.
        experience.running += publication.assets.count
        for asset in publication.assets {
            experience.fetching.append(Task { [weak self, weak experience] in
                defer { self?.fetchEnded(experience) }
                do {
                    if let scheduler {
                        _ = try await scheduler.run(key: asset.sha256, priority: .prefetch) {
                            try await files.ensure(
                                key: asset.key,
                                sha256: asset.sha256,
                                sizeBytes: asset.sizeBytes,
                                base: base
                            )
                        }
                    } else {
                        _ = try await files.ensure(
                            key: asset.key,
                            sha256: asset.sha256,
                            sizeBytes: asset.sizeBytes,
                            base: base
                        )
                    }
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
    private func refetch(
        _ experience: Listed,
        services: PrimerExperienceServices,
        settleAfterSyncOpen: Bool = true
    ) {
        var budget = SyncPlanReadBudget()
        refetch(experience, services: services, settleAfterSyncOpen: settleAfterSyncOpen, syncPlanBudget: &budget)
    }

    private func refetch(
        _ experience: Listed,
        services: PrimerExperienceServices,
        settleAfterSyncOpen: Bool = true,
        syncPlanBudget: inout SyncPlanReadBudget
    ) {
        experience.unfetched = false
        experience.fetching.forEach { $0.cancel() }
        experience.fetching = []
        fetch(experience, services: services, settleAfterSyncOpen: settleAfterSyncOpen, syncPlanBudget: &syncPlanBudget)
    }

    /// The plan of `experience` is on the device: decode once into a shared
    /// [`NuxMachinePlanHandle`], read which events its client starts on and
    /// their compiler-derived server-answer dependency classification, and
    /// open it from now.
    private func open(_ experience: Listed, plan: Data, settleAfter: Bool = true) {
        do {
            let planHandle = try NuxMachinePlanHandle(plan: plan)
            let session = try planHandle.openSession()
            let declaredStarts = try session.starts()
            let nativeClientStarts = declaredStarts.enumerated().filter { _, entry in
                entry.place == .client && entry.surface != .web
            }
            let starts = nativeClientStarts.map(\.element.event)
            var eventPolicies: [String: PrimerLaunchStartPolicy] = [:]
            if let classifier = launchStartPolicyClassifier {
                let overridePolicy = classifier(experience.publication, session)
                experience.launchStartPolicy = overridePolicy
                for event in starts {
                    eventPolicies[event] = overridePolicy
                }
            } else {
                var anyServerGated = false
                for (index, entry) in nativeClientStarts {
                    let requiresServer: Bool
                    do {
                        requiresServer = try planHandle.startEntryRequiresServerAnswers(at: index)
                    } catch {
                        requiresServer = true
                    }
                    if requiresServer {
                        anyServerGated = true
                        eventPolicies[entry.event] = .serverGated
                    } else if eventPolicies[entry.event] == nil {
                        eventPolicies[entry.event] = .clientReady
                    }
                }
                experience.launchStartPolicy = anyServerGated
                    ? .serverGated
                    : (starts.isEmpty ? .defaultLaunchWait : .clientReady)
            }
            experience.opened = (plan, planHandle, Date(), Set(starts), eventPolicies)
            logger.info("nux.open \(experience.id, privacy: .public) starts on \(starts, privacy: .public)")
            handKeptTracks(of: experience, in: session)
        } catch {
            logger.error("""
                nux.open \(experience.id, privacy: .public) refused: \(String(describing: error), privacy: .public)
                """)
        }
        if settleAfter {
            settle()
        }
    }

    /// What the device kept for the listed person on `experience` may hold
    /// tracks a kill stopped before they were captured: they go now, under
    /// the same ids, whether or not the Experience starts again. Those
    /// already captured are kept once by the queue.
    private func handKeptTracks(of experience: Listed, in session: NuxMachineSession) {
        guard case .listed(_, _, let person) = wanted, let services, let tracks else { return }
        let place = PrimerDisk.Kept(person: person, experience: experience.id, plan: experience.publication.plan.sha256)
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

    // MARK: Device Sync

    /// Collects the currently held copies across all live devices for the active person,
    /// tagged with that person's authorized distinct IDs so `SyncCoordinator` never
    /// sends an outgoing customer's copies on an identity-changing sync batch.
    private func collectHeldCopies() async -> HeldCopies {
        guard services != nil, let currentPerson = here, hereDistinctId != nil else {
            return HeldCopies(installId: nil, distinctIds: [], copies: [])
        }
        let allowedIds = Array(hereAllowedDistinctIds)
        let activeDevices = devices
            .filter { entry in
                !entry.value.ended && entry.key.person == currentPerson
            }
            .sorted { ($0.key.experience, $0.key.plan) < ($1.key.experience, $1.key.plan) }
        var copies: [HeldCopy] = []
        for (kept, device) in activeDevices {
            guard !device.ended, here == currentPerson else { continue }
            if let held = await device.heldCopyForSync() {
                copies.append(HeldCopy(
                    experience: kept.experience,
                    id: held.record,
                    generation: held.generation,
                    entry: held.entry
                ))
            }
        }
        return HeldCopies(installId: activeDeviceInstallId, distinctIds: allowedIds, copies: copies)
    }

    private func allowedDeviceDistinctIds(for person: UInt64) -> Set<String> {
        guard here == person, hereDistinctId != nil else { return [] }
        return hereAllowedDistinctIds
    }

    private func acceptsDeviceIdentity(_ distinctId: String?, for person: UInt64) -> Bool {
        guard let distinctId else { return false }
        return allowedDeviceDistinctIds(for: person).contains(distinctId)
    }

    /// Applies an updated `SyncStateSnapshot` from `SyncCoordinator.stateUpdates`.
    private func applyDeviceState(_ snapshot: SyncStateSnapshot) {
        guard let services else { return }
        guard snapshot.stateSequence >= lastAppliedStateSequence else { return }
        lastAppliedStateSequence = snapshot.stateSequence
        appliedInlineEpoch = snapshot.inlineProtectionEpoch.value

        if let incomingInstallId = snapshot.installId {
            if let previousInstallId = activeDeviceInstallId, previousInstallId != incomingInstallId {
                // New install after reset: retire every old-install session, record, disk,
                // and refusal even if the distinct ID stayed the same.
                services.productCache?.clearEntitlements()
                activeDeviceInstallId = incomingInstallId
                pendingInitialDeviceSnapshot = nil
                wanted = .withdrawn
                catalogIncomplete = false
                catalogProvisional = false
                retainedOmittedFiles.removeAll()
                endingAll = true
                refusals = [:]
                rounds.dropAll()
                wipeDisksWithoutPreservingTracks = true
                list()
                settle()
                disk(services).keep([])
                wipeDisksWithoutPreservingTracks = false
            } else {
                activeDeviceInstallId = incomingInstallId
            }
        }
        if snapshot.isTombstoned {
            services.productCache?.clearEntitlements()
            pendingInitialDeviceSnapshot = nil
            wanted = .withdrawn
            catalogIncomplete = false
            catalogProvisional = false
            retainedOmittedFiles.removeAll()
            endingAll = true
            refusals = [:]
            rounds.dropAll()
            wipeDisksWithoutPreservingTracks = true
            list()
            settle()
            disk(services).keep([])
            wipeDisksWithoutPreservingTracks = false
            return
        }
        guard let person = here, let currentId = hereDistinctId else {
            pendingInitialDeviceSnapshot = snapshot
            return
        }
        let mayListPublications: Bool
        if let snapDistinctId = snapshot.distinctId {
            guard acceptsDeviceIdentity(snapDistinctId, for: person) else {
                logger.info("nux.deviceSync ignoring snapshot for non-active distinctId")
                return
            }
            mayListPublications = (snapDistinctId == currentId)
            if mayListPublications {
                hereAllowedDistinctIds = [currentId]
            }
        } else {
            // Published catalog from `/v1/published` before the first `/v1/sync` has no
            // `distinctId` yet; list it unless we are awaiting a sign-in transition.
            mayListPublications = (hereAllowedDistinctIds == [currentId])
        }
        // Only readmit Experience listings once the snapshot confirms the active
        // `currentId`; during first sign-in, older anonymous-alias snapshots may
        // still inform already-open devices without relisting withdrawn Experiences.
        let effectiveAssetBase = snapshot.assetBaseUrl
            ?? snapshot.published?.assetBaseUrl.flatMap(SyncEndpoints.validatedOrigin)
            ?? services.syncChannel?.fallbackAssetBaseURL
        let defaultEnv = services.syncChannel?.defaultPublicationEnvironment ?? "live"
        let trustRoots = services.syncChannel?.publicationTrustRoots ?? []
        if mayListPublications, let published = snapshot.published, let assetBase = effectiveAssetBase {
            let publications: [PrimerPublication]
            if let preverified = published.verifiedCatalog,
               preverified.matches(defaultEnvironment: defaultEnv, trustRoots: trustRoots) {
                publications = preverified.publications
            } else {
                let cacheKey = VerifiedCatalogCacheKey(
                    published: published,
                    defaultEnvironment: defaultEnv,
                    trustRoots: trustRoots
                )
                if let cached = verifiedCatalogCache, cached.key == cacheKey {
                    publications = cached.publications
                } else {
                    let verified = published.experiences.compactMap {
                        PrimerPublication(
                            syncEntry: $0,
                            defaultEnvironment: defaultEnv,
                            trustedKeys: trustRoots
                        )
                    }
                    verifiedCatalogCache = (key: cacheKey, publications: verified)
                    publications = verified
                }
            }
            let nextIncomplete = published.hasDroppedEntries
            let nextProvisional = published.isProvisional
            let nextWanted = Wanted.listed(publications: publications, base: assetBase, person: person)
            let changed: Bool
            if case .listed(let currentPubs, let currentBase, let currentPerson) = wanted {
                changed = currentPubs != publications
                    || currentBase != assetBase
                    || currentPerson != person
                    || catalogIncomplete != nextIncomplete
                    || catalogProvisional != nextProvisional
            } else {
                changed = true
            }
            if changed || openListings.contains(where: \.unfetched) {
                catalogIncomplete = nextIncomplete
                catalogProvisional = nextProvisional
                wanted = nextWanted
                list()
                settle()
            }
        }
        // Only forward snapshots whose `records` or `answers` came from a live `/v1/sync`
        // (`recordsSyncSequence > 0` or `answersSyncSequence > 0`) — never persisted disk
        // hydration or non-sync `applyFacts` / Edge `/v1/published` publications.
        guard snapshot.recordsSyncSequence.value > 0 || snapshot.answersSyncSequence > 0,
              snapshot.distinctId != nil else { return }
        for (kept, device) in devices where kept.person == person && !device.ended {
            device.receiveSyncSnapshot(snapshot)
        }
    }

    // MARK: The world

    /// Watch the network path while any Experience is open or waits to fetch
    /// its plan and views again, or any record is; stop once none is.
    private func watchConnection() {
        let anyOpen = openListings.contains { $0.opened != nil || $0.unfetched }
            || records.contains { !$0.closing } || !devices.isEmpty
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
    /// fetch again each plan and views that could not be fetched. The path
    /// monitor calls it, while one watches; so may a test, in its place.
    package func connectionChanged(_ now: Bool) {
        guard monitor != nil, online != now else { return }
        online = now
        tellEach(.online(now))
        guard now, let services else { return }
        for device in devices.values { device.reconnected() }
        for experience in openListings where experience.unfetched { refetch(experience, services: services) }
    }

    /// For tests: inspect the currently held copies `PrimerHost` would advertise in `have`.
    package func collectHeldCopiesForTesting() async -> HeldCopies {
        await collectHeldCopies()
    }

    /// For tests: what the session of the device of `experience`, for the
    /// person on the device, was last told of where she is and the world.
    package func told(_ experience: String) -> NuxMachineTold? {
        devices.first { $0.key.experience == experience }?.value.told
    }

    /// For tests: the presenter of the record of `experience` that runs,
    /// not closing.
    package func presenter(_ experience: String) -> NuxMachineSheetPresenter? {
        records.first { !$0.closing && $0.experience.publication.experienceId == experience }?.presenter
    }

    /// For tests: end the session of the device of `experience` as a host's
    /// own fault ends it, on the record that runs on it.
    package func fault(_ experience: String) async {
        await devices.first { $0.key.experience == experience }?.value.fault()
    }

    /// Whether the device has a connection, as the path last said, or as it
    /// stands now before it has said.
    private var currentlyOnline: Bool {
        online ?? (monitor?.currentPath.status == .satisfied)
    }

    private func disk(_ services: PrimerExperienceServices) -> PrimerDisk {
        PrimerDisk(directory: services.directory.appendingPathComponent("disk", isDirectory: true))
    }

    /// The view controller on top of the app's key window.
    package static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first { $0.activationState == .foregroundActive }?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? (UIApplication.shared.delegate?.window ?? nil)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// When a record or listing is over and leaves the host: what waits for it
/// (the host's end) goes on then.
@MainActor
private final class PrimerEnding {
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

extension NuxMachineValue {
    /// An event's value as the machine takes it.
    init(_ value: PrimerEventValue) {
        switch value {
        case .bool(let value): self = .bool(value)
        case .number(let value): self = .number(value)
        case .text(let value): self = .text(value)
        }
    }
}

extension NuxMachineSheetStatus.Record {
    /// Over: ended, faulted or never started.
    var isFinal: Bool {
        switch self {
        case .ended, .fault, .didNotStart: true
        case .notStarted, .open: false
        }
    }
}
private final class PrimerAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var deferred = false
    private let generation: UInt64
    @MainActor private weak var device: PrimerDevice?

    @MainActor
    init(device: PrimerDevice, generation: UInt64) {
        self.device = device
        self.generation = generation
    }

    var isDeferred: Bool { lock.withLock { deferred } }

    func revalidate() async -> Bool {
        let generation = self.generation
        let valid = await MainActor.run {
            guard let device = self.device, !device.ended else { return false }
            return device.hasLiveAnswer && device.currentLiveAnswerGeneration == generation
        }
        if !valid {
            lock.withLock { deferred = true }
        }
        return valid
    }
}

#endif
