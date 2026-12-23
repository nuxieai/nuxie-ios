import Foundation
import Nux

/// What runs the Nux Experiences an admitted profile lists, when the app
/// sets one ([`NuxieConfiguration.nuxExperiences`]). `Nuxie` hands it the
/// services it works through, each admitted profile's publications and each
/// committed event; `Nuxie` never runs a Nux Experience itself and never
/// imports the machine. With none set, nothing is subscribed and no Nux file
/// is fetched.
package protocol PrimerExperienceRunner: AnyObject, Sendable {
    /// The services the runner works through, once each time the SDK sets
    /// up. A profile can arrive before it; the runner keeps the latest and
    /// acts on it here.
    func begin(_ services: PrimerExperienceServices) async
    /// Who is on this device: an opaque key, the same through an anonymous
    /// person's sign-in and new for another person or after a reset. Said
    /// after `begin`, and on the main actor as identity changes, before
    /// anything else hears of the change and before any profile of the
    /// arriving person. What a record and a disk hold belongs to the person
    /// they were made for, and never reaches another: everything of anyone
    /// else's ends and goes at once, with no ending reported. The key never
    /// leaves the device.
    @MainActor func personIs(_ person: UInt64)
    /// Variant carrying the active distinct ID alongside the opaque person key so a Sync-backed
    /// runner can scope held copies and server answers to the active customer.
    @MainActor func personIs(_ person: UInt64, distinctId: String)
    /// The Nux Experiences an admitted profile lists, in the profile's
    /// order, and the base their files' keys are under. `person` is whose
    /// profile it is ([`personIs(_:)`]), read while its distinct ID was
    /// current: a profile of anyone but the person on the device lists
    /// nothing. Until the first such call after `begin`, the runner keeps
    /// every file it stored.
    ///
    /// `admission` orders what the profile channel hands the runner: each
    /// admission the SDK begins or withdraws is numbered above the one
    /// before. A call numbered below one the runner already heard comes
    /// from an admission since superseded, and changes nothing. The channel
    /// makes one call at a time, and a withdrawal as its admission begins,
    /// so a withdrawal is heard before any profile of a later admission.
    func profile(_ publications: [PrimerPublication], assetBase: URL, person: UInt64, admission: UInt64) async
    /// The profile that listed them is gone, for `reason`. No publication is
    /// listed until a profile is admitted again. `admission` orders it as
    /// for [`profile(_:assetBase:person:admission:)`].
    func withdraw(admission: UInt64, reason: PrimerWithdrawal) async
    /// The person left the app (`here` false: it entered the background) or
    /// came back to it (it is about to enter the foreground), as the SDK's
    /// lifecycle hears it, on the main actor as UIKit posts it, so a runner
    /// can begin a background task before the app is suspended. Resigning
    /// active is not leaving. Said whenever it changes, before `begin` too.
    @MainActor func presence(here: Bool)
    /// An event the SDK committed. Only an event committed for the person on
    /// the device, whose profile is listed, starts anything. A track one of
    /// the runner's own Experiences made, captured through
    /// [`PrimerExperienceServices.tracks`], is offered too, once.
    func offer(_ event: PrimerEvent) async
    /// The SDK shut down: every record ends and its pages go, nothing more
    /// is fetched or watched, and the runner lets go of the services it was
    /// given, so a later setup begins it afresh. The files it stored stay.
    /// Called once nothing else calls the runner.
    func end() async
    /// What a profile request for `person` sends for her Nux Experiences
    /// (`POST /profile`'s `installId`, `open` and `nuxCopies`), said just
    /// before the request goes. None when the runner has nothing to say for
    /// her: the request carries no Nux field. Every asks the runner gives is
    /// settled later by exactly one
    /// [`profileAnswered(_:to:)`](PrimerExperienceRunner/profileAnswered(_:to:)).
    func profileAsks(for person: UInt64) async -> PrimerProfileAsks?
    /// The answers the reply to `asks` carried, read from a reply heard from
    /// the network in this process: none for a 304, a failure or a reply
    /// with none. Never kept past this process.
    func profileAnswered(_ answers: [PrimerProfileAnswer], to asks: PrimerProfileAsks) async
    /// `true` when the runner subscribes directly to `PrimerSyncChannel.stateUpdates`
    /// and handles published catalogs and tombstones without the legacy `profile`/`withdraw` bridge.
    var handlesSyncStateDirectly: Bool { get }
    /// Dismisses any currently presented Nux Experience.
    @MainActor func dismiss() async
    /// Immediately presents the Experience identified by `experienceId` in response to a
    /// remote W25 `show_experience` PreviewSession command.
    @MainActor func presentPreviewExperience(_ experienceId: String) async
    /// Delivers a completed or cancelled App-to-Web surface session return onto any waiting
    /// native Experience record matching `webReturn`.
    @MainActor func handleWebSurfaceReturn(_ webReturn: PrimerWebSurfaceReturn) async
}

extension PrimerExperienceRunner {
    package var handlesSyncStateDirectly: Bool { false }
    @MainActor package func personIs(_ person: UInt64, distinctId: String) {
        personIs(person)
    }
    package func profileAsks(for person: UInt64) async -> PrimerProfileAsks? { nil }
    package func profileAnswered(_ answers: [PrimerProfileAnswer], to asks: PrimerProfileAsks) async {}
    @MainActor package func dismiss() async {}
    @MainActor package func presentPreviewExperience(_ experienceId: String) async {}
    @MainActor package func handleWebSurfaceReturn(_ webReturn: PrimerWebSurfaceReturn) async {}
}

/// Cross-surface return payload delivered to `PrimerExperienceRunner` when a hosted web surface
/// session completes or cancels (via `/r/<token>` claim redemption or foreground reconciliation).
package struct PrimerWebSurfaceReturn: Equatable, Sendable {
    package let sessionId: String?
    package let authoredExperienceId: String?
    package let experienceId: String?
    package let returnRoute: String?
    package let returnParams: [String: String]
    package let returnMode: WebReturnMode
    package let persistedState: [String: WebJSONValue]
    package let cancelled: Bool
    package let person: UInt64

    package init(
        sessionId: String? = nil,
        authoredExperienceId: String? = nil,
        experienceId: String? = nil,
        returnRoute: String? = nil,
        returnParams: [String: String] = [:],
        returnMode: WebReturnMode = .replace,
        persistedState: [String: WebJSONValue] = [:],
        cancelled: Bool = false,
        person: UInt64
    ) {
        self.sessionId = sessionId
        self.authoredExperienceId = authoredExperienceId
        self.experienceId = experienceId
        self.returnRoute = returnRoute
        self.returnParams = returnParams
        self.returnMode = returnMode
        self.persistedState = persistedState
        self.cancelled = cancelled
        self.person = person
    }
}

/// Bridge allowing a native Experience runner to open pre-staged App-to-Web surface sessions.
package protocol PrimerWebSurfaceService: Sendable {
    func openWebSurfaceSession(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64,
        onSessionReady: (@Sendable (String) async -> Void)?
    ) async throws -> WebSession
}

extension PrimerWebSurfaceService {
    package func openWebSurfaceSession(
        _ request: WebSessionRequest,
        expectedPersonGeneration: UInt64
    ) async throws -> WebSession {
        try await openWebSurfaceSession(
            request,
            expectedPersonGeneration: expectedPersonGeneration,
            onSessionReady: nil
        )
    }
}

/// Why the profile that listed the Nux Experiences went.
package enum PrimerWithdrawal: Equatable, Sendable {
    /// Identify named a different person, or the SDK was reset. The runner
    /// heard who is here from `personIs` as identity changed, so this only
    /// moves the admission on.
    case personChanged
    /// The SDK's profiles were all cleared.
    case cleared
    /// The person's locale changed.
    case locale
    /// Identify named the same person: an anonymous person signed in.
    case signedIn
    /// The person's cached profile was refused.
    case refused
}

/// What the runner works through: where it keeps what outlives the process,
/// the publications' stored files, the app's store, this install's own id,
/// the SDK's event queue for the tracks its Experiences make, and the
/// server.
package struct PrimerExperienceServices: Sendable {
    /// The runner's own folder in the SDK's Application Support folder.
    package let directory: URL
    package let files: PrimerFiles
    package let store: any PrimerStoreService
    /// This install's own id: made once, kept in the runner's folder, and
    /// the same through sign-in, sign-out and reset. Part of a track's
    /// event id ([`PrimerTrackID`]), and the device's name for itself to the
    /// server (`POST /nux` names it as `installId`).
    package let install: UUID
    package let tracks: any PrimerTrackService
    /// How a session reaches the server (`POST /nux`, retired once PR 3 wires `syncChannel`).
    package let transport: any PrimerTransport
    /// Unified sync channel for `apps/nuxie-device` (`/v1/sync`, `/v1/call`, `/v1/wait`).
    package let syncChannel: (any PrimerSyncChannel)?
    /// Clock used for store read deadlines.
    package let sleepProvider: any SleepProviderProtocol
    /// Persistent disk cache of StoreKit products and entitlement snapshots
    /// (`UNIV-6488`), cleared of ownership state on reset/sign-out.
    package let productCache: PrimerProductDiskCache?
    /// Injectable URL opener for `nux/app`'s `open_link(url)` (`UNIV-7558`).
    /// When `nil`, the edge opens validated URLs through `UIApplication.shared.open`.
    package let openLink: (@Sendable (URL) async -> Bool)?
    /// Cross-surface web session service used when a native Experience crosses onto `surface="web"`.
    package let webSurface: (any PrimerWebSurfaceService)?
    /// Local-only startup timing metrics recorder owned by `NuxieCore`.
    package let startupMetrics: PrimerStartupMetrics?
    /// Synchronously hydrated, Ed25519-verified startup snapshot from `SyncStore`
    /// so `PrimerHost` can list cached experiences and `starts` on Frame 0 without
    /// waiting for async coordinator actor hops.
    package let initialSnapshot: SyncStateSnapshot?
    /// Whether haptic actuation is enabled for presented experiences.
    package let hapticsEnabled: Bool
    /// Optional host-provided haptic adapter overriding default platform actuation.
    package let hapticAdapter: (any NuxHapticAdapter)?

    package init(directory: URL, files: PrimerFiles, store: any PrimerStoreService, install: UUID,
                 tracks: any PrimerTrackService, transport: any PrimerTransport = PrimerNoServer(),
                 syncChannel: (any PrimerSyncChannel)? = nil,
                 sleepProvider: any SleepProviderProtocol = SystemSleepProvider(),
                 productCache: PrimerProductDiskCache? = nil,
                 openLink: (@Sendable (URL) async -> Bool)? = nil,
                 webSurface: (any PrimerWebSurfaceService)? = nil,
                 startupMetrics: PrimerStartupMetrics? = nil,
                 initialSnapshot: SyncStateSnapshot? = nil,
                 hapticsEnabled: Bool = true,
                 hapticAdapter: (any NuxHapticAdapter)? = nil) {
        self.directory = directory
        self.files = files
        self.store = store
        self.install = install
        self.tracks = tracks
        self.transport = transport
        self.syncChannel = syncChannel
        self.sleepProvider = sleepProvider
        self.productCache = productCache
        self.openLink = openLink
        self.webSurface = webSurface
        self.startupMetrics = startupMetrics
        self.initialSnapshot = initialSnapshot
        self.hapticsEnabled = hapticsEnabled
        self.hapticAdapter = hapticAdapter
    }
}

/// A transport that never reaches a server: every request is kept for later,
/// as with no connection. For a runner set up without one, as tests do.
package struct PrimerNoServer: PrimerTransport {
    package init() {}

    package func post(_ request: PrimerRequest, for person: UInt64) async -> PrimerReply {
        .later("nux.no_server")
    }
}

/// The SDK's own event queue, as a Nux Experience's `track` reaches it.
///
/// A track is captured with the event id and moment the runner gives it,
/// so the same track captured again, in this launch or after a kill, is
/// the same event: the queue keeps it once and it leaves once, in the
/// SDK's `/batch` call. The first time it is captured it is routed as
/// `Nuxie.track` routes an event: to the Journey runtime's triggers, the
/// app's delegate and the Nux runner's starts ([`PrimerExperienceRunner.offer(_:)`]).
package protocol PrimerTrackService: Sendable {
    /// Capture `track` for its person, under her distinct ID as it is now.
    /// True once it is in the queue, newly or as a repeat, and when it never
    /// will be because she is no longer the person on the device. False
    /// when it could not be captured now: the runner offers it again.
    func capture(_ track: PrimerTrack) async -> Bool
}

/// A track a Nux Experience made on this device, as the queue takes it.
package struct PrimerTrack: Equatable, Sendable {
    /// The event's name.
    package let name: String
    /// Her properties: the text of a JSON object, as the machine gave it.
    package let properties: String
    /// The Experience that made it, added to its properties as
    /// `experience_id`.
    package let experienceId: String
    /// Its event id ([`PrimerTrackID`]).
    package let eventId: UUID
    /// The moment it was made.
    package let at: Date
    /// The person on the device it was made for
    /// ([`PrimerExperienceRunner.personIs(_:)`]).
    package let person: UInt64

    package init(name: String, properties: String, experienceId: String, eventId: UUID, at: Date,
                 person: UInt64) {
        self.name = name
        self.properties = properties
        self.experienceId = experienceId
        self.eventId = eventId
        self.at = at
        self.person = person
    }
}

/// A committed event as a Nux Experience hears it: its name, the moment
/// `track` captured it, each of its properties that is a boolean, a number
/// or a text, by name, and the person on the device it was captured for,
/// read with its distinct ID as it was tracked.
package struct PrimerEvent: Equatable, Sendable {
    package let name: String
    package let at: Date
    package let values: [String: PrimerEventValue]
    package let person: UInt64

    package init(name: String, at: Date, values: [String: PrimerEventValue], person: UInt64) {
        self.name = name
        self.at = at
        self.values = values
        self.person = person
    }

    init(name: String, properties: [String: Any], at: Date, person: UInt64) {
        var values: [String: PrimerEventValue] = [:]
        for (key, property) in properties {
            if let value = PrimerEventValue(property) {
                values[key] = value
            } else {
                LogDebug("Nux: \(name) property \(key) is not a boolean, a number or a text; not handed in")
            }
        }
        self.init(name: name, at: at, values: values, person: person)
    }
}

/// One value of an event's property, as an event's declared value can take it.
package enum PrimerEventValue: Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case text(String)

    /// `property` as a value: a boolean, a finite number or a text, and none
    /// for anything else.
    init?(_ property: Any) {
        if let number = property as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
                return
            }
            guard number.doubleValue.isFinite else { return nil }
            self = .number(number.doubleValue)
        } else if let text = property as? String {
            self = .text(text)
        } else {
            return nil
        }
    }
}

/// The app's store as a Nux Experience's `nux/store` calls reach it.
///
/// A purchase or restore is for `person`, the person on the device its
/// record runs for ([`PrimerExperienceRunner.personIs(_:)`]). It begins only
/// while she is still here, and then for her distinct ID as it begins, so an
/// anonymous person who has signed in since is still served. One begun after
/// identify named someone else, or after a reset, is refused: `failed`, with
/// nothing bought or restored for anyone.
///
/// A purchase is offered by `publication`, the Nux Experience version its
/// record runs, and is attributed to that version.
package protocol PrimerStoreService: Sendable {
    /// The App Store product `id`, or none when the store has no such
    /// product. It throws a [`PrimerStoreFailure`] when the store cannot say.
    func product(id: String) async throws -> PrimerStoreProduct?
    /// Whether the current person holds an active entitlement or verified
    /// transaction for `id`. Throws a [`PrimerStoreFailure`] if unavailable.
    func has(id: String) async throws -> Bool
    /// Buy the product `id` for `person`, offered by `publication`.
    func purchase(id: String, for person: UInt64, from publication: PrimerPublication) async -> PrimerPurchaseStatus
    /// Restore `person`'s purchases.
    func restore(for person: UInt64) async -> PrimerPurchaseStatus
}

extension PrimerStoreService {
    package func has(id: String) async throws -> Bool {
        try await product(id: id)?.owned ?? false
    }
}

/// Why the store could not answer a product request.
package enum PrimerStoreFailure: Error, Equatable, Sendable {
    /// The device has no connection.
    case offline
    /// The store did not answer in time.
    case timeout
    /// Anything else, as the store described it.
    case other(String)
}

/// An introductory offer on a subscription product, as `nux/store`'s
/// `Product` carries it.
package struct PrimerStoreOffer: Codable, Equatable, Sendable {
    /// How the store charges the introductory phase (`StoreKit`'s
    /// `paymentMode`, matching `nux/store`'s `offer` enum).
    package enum Kind: String, Codable, Equatable, Sendable {
        case freeTrial = "free_trial"
        case payAsYouGo = "pay_as_you_go"
        case payUpFront = "pay_up_front"
    }

    package let kind: Kind
    /// The introductory price formatted by the store (`offer.displayPrice`).
    package let price: String?
    /// The unit of one introductory period (`day`, `week`, `month`, `year`).
    package let period: String?
    /// How many units one introductory period lasts (`offer.period.value`).
    package let units: Double?
    /// How many introductory periods the offer lasts (`offer.periodCount`).
    package let periods: Double?
    /// Whether this person is eligible for the introductory offer.
    package let eligible: Bool

    package init(kind: Kind, price: String?, period: String?, units: Double?, periods: Double?, eligible: Bool) {
        self.kind = kind
        self.price = price
        self.period = period
        self.units = units
        self.periods = periods
        self.eligible = eligible
    }
}

/// A product, as `nux/store`'s `Product` holds it.
package struct PrimerStoreProduct: Codable, Equatable, Sendable {
    package let id: String
    package let title: String
    /// Its price, as the store formats it.
    package let price: String
    /// How often it renews: `day`, `week`, `month` or `year`, and empty for a
    /// product that does not renew.
    package let period: String
    /// Its price for one month, for a product that renews monthly or yearly.
    package let perMonth: String?
    /// Whether the person holds it now.
    package let owned: Bool
    /// Its introductory offer, when the product carries one (reported with
    /// `eligible == false` when the person cannot take it).
    package let offer: PrimerStoreOffer?

    package init(id: String, title: String, price: String, period: String,
                 perMonth: String?, owned: Bool, offer: PrimerStoreOffer? = nil) {
        self.id = id
        self.title = title
        self.price = price
        self.period = period
        self.perMonth = perMonth
        self.owned = owned
        self.offer = offer
    }
}

/// `nux/store`'s `PurchaseStatus`.
package enum PrimerPurchaseStatus: String, Equatable, Sendable {
    case completed, cancelled, failed, pending
}
